import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const migrationPath = "supabase/migrations/20261202181300_customer_order_stock_reservation.sql";
const lifecycleMigrationPath = "supabase/migrations/20261202182600_stock_order_cancellation_notifications.sql";
const read = file => readFile(path.join(root, file), "utf8");

async function orderFunction() {
  const migration = await read(migrationPath);
  const functionSql = migration.match(
    /CREATE OR REPLACE FUNCTION public\.place_customer_order\([\s\S]*?\n\$\$;/
  )?.[0];
  assert.ok(functionSql, "stock migration should replace place_customer_order");
  return { migration, functionSql };
}

async function lifecycleFunctions() {
  const migration = await read(lifecycleMigrationPath);
  const cancelFunction = migration.match(
    /CREATE OR REPLACE FUNCTION public\.cancel_order\([\s\S]*?\n\$\$;/
  )?.[0];
  const placeFunction = migration.match(
    /CREATE OR REPLACE FUNCTION public\.place_customer_order\([\s\S]*?\n\$\$;/
  )?.[0];

  assert.ok(cancelFunction, "lifecycle migration should replace cancel_order");
  assert.ok(placeFunction, "lifecycle migration should replace place_customer_order");
  return { migration, cancelFunction, placeFunction };
}

test("sufficient stock is reserved using the existing available-quantity model", async () => {
  const { migration, functionSql } = await orderFunction();

  assert.match(functionSql, /quantity_on_hand - v_balance\.quantity_reserved < v_quantity/);
  assert.match(functionSql, /SET quantity_reserved = quantity_reserved \+ v_quantity/);
  assert.match(functionSql, /WHERE id = v_balance\.id\s+AND quantity_on_hand - quantity_reserved >= v_quantity/);
  assert.match(functionSql, /'customer_order_reservation',\s*0,\s*v_quantity/);
  assert.match(functionSql, /SET status = 'ready'/);
  assert.match(migration, /customer_order_reservation[\s\S]*reserved_delta > 0/);
});

test("insufficient stock and zero or invalid quantities are rejected", async () => {
  const { functionSql } = await orderFunction();

  assert.match(functionSql, /!~ '\^\[1-9\]\[0-9\]\{0,4\}\$'/);
  assert.match(functionSql, /RAISE EXCEPTION 'Insufficient available product stock'/);
  assert.match(functionSql, /RAISE EXCEPTION 'Each order item requires a valid product id and positive integer quantity'/);
});

test("competing orders serialize on inventory rows in stable product order", async () => {
  const { functionSql } = await orderFunction();
  const orderedItems = functionSql.indexOf("ORDER BY (requested.value->>'product_id')::UUID");
  const rowLock = functionSql.indexOf("FOR UPDATE");
  const stockCheck = functionSql.indexOf("quantity_on_hand - v_balance.quantity_reserved < v_quantity");

  assert.notEqual(orderedItems, -1, "lock acquisition should use stable product ordering");
  assert.ok(rowLock > orderedItems, "inventory row lock should occur after ordered item selection");
  assert.ok(stockCheck > rowLock, "stock should be checked only after locking the balance");
});

test("matching idempotency retries return before locking or reserving stock", async () => {
  const { functionSql } = await orderFunction();
  const idempotencyLookup = functionSql.indexOf("AND o.request_key = p_request_key");
  const duplicateReturn = functionSql.indexOf("RETURN v_order_id", idempotencyLookup);
  const firstStockLock = functionSql.indexOf("FOR UPDATE");
  const firstReservation = functionSql.indexOf("SET quantity_reserved = quantity_reserved + v_quantity");

  assert.notEqual(idempotencyLookup, -1);
  assert.ok(duplicateReturn > idempotencyLookup);
  assert.ok(firstStockLock > duplicateReturn);
  assert.ok(firstReservation > duplicateReturn);
});

test("order, stock reservation, ledger, and delivery totals share one atomic RPC", async () => {
  const { functionSql } = await orderFunction();
  const orderInsert = functionSql.indexOf("INSERT INTO public.orders");
  const stockUpdate = functionSql.indexOf("SET quantity_reserved = quantity_reserved + v_quantity");
  const stockLedger = functionSql.indexOf("'customer_order_reservation'");
  const historyInsert = functionSql.indexOf("INSERT INTO public.order_history");
  const orderTotals = functionSql.indexOf("total = v_subtotal + v_delivery_fee");

  assert.ok(orderInsert >= 0);
  assert.ok(stockUpdate > orderInsert);
  assert.ok(stockLedger > stockUpdate);
  assert.ok(orderTotals > stockLedger);
  assert.ok(historyInsert > orderTotals);
  assert.match(functionSql, /v_delivery_fee NUMERIC\(14, 2\) := 150/);
  assert.match(functionSql, /SELECT p\.unit_price, p\.name/);
});

test("stock reservation migration alone inserts the same deduplicated ready notification", async () => {
  const { functionSql } = await orderFunction();
  const { placeFunction } = await lifecycleFunctions();
  const notificationStart = functionSql.indexOf("INSERT INTO public.notifications");
  const orderHistory = functionSql.indexOf("INSERT INTO public.order_history");
  const firstReturn = functionSql.indexOf("RETURN v_order_id");
  const finalReturn = functionSql.lastIndexOf("RETURN v_order_id");
  const lifecycleNotificationStart = placeFunction.indexOf("INSERT INTO public.notifications");

  assert.ok(notificationStart > orderHistory);
  assert.ok(notificationStart > firstReturn);
  assert.ok(notificationStart < finalReturn);
  assert.equal((functionSql.match(/INSERT INTO public\.notifications/g) || []).length, 1);
  assert.notEqual(lifecycleNotificationStart, -1);
  assert.equal(
    functionSql.slice(notificationStart, finalReturn).trim(),
    placeFunction.slice(
      lifecycleNotificationStart,
      placeFunction.indexOf("RETURN v_order_id", lifecycleNotificationStart)
    ).trim()
  );

  const notificationSql = functionSql.slice(notificationStart, finalReturn);
  assert.match(notificationSql, /SELECT o\.customer_id, 'order_ready', 'Order ready'/);
  assert.match(notificationSql, /'Your order is ready for dispatch\.'/);
  assert.match(notificationSql, /WHERE o\.id = v_order_id/);
  assert.match(notificationSql, /WHERE n\.order_id = o\.id\s+AND n\.notification_type = 'order_ready'/);
});

test("ready cancellation is restricted to undispatched stock-backed orders", async () => {
  const { cancelFunction } = await lifecycleFunctions();
  const orderLock = cancelFunction.indexOf("FOR UPDATE");
  const alreadyCancelled = cancelFunction.indexOf("IF v_status = 'cancelled'");
  const release = cancelFunction.indexOf("SET quantity_reserved = quantity_reserved - v_item.quantity");

  assert.ok(orderLock >= 0);
  assert.ok(alreadyCancelled > orderLock);
  assert.ok(release > alreadyCancelled);
  assert.match(cancelFunction, /IF v_status = 'ready' THEN/);
  assert.match(cancelFunction, /it\.transaction_type = 'customer_order_reservation'/);
  assert.match(cancelFunction, /it\.transaction_type = 'dispatch'/);
  assert.match(cancelFunction, /t\.order_id = p_order_id/);
  assert.match(cancelFunction, /a\.order_id = p_order_id/);
  assert.match(cancelFunction, /ELSIF v_status NOT IN \('pending', 'processing'\)/);
});

test("ready cancellation releases only reserved finished goods and records its ledger entry", async () => {
  const { migration, cancelFunction } = await lifecycleFunctions();

  assert.match(cancelFunction, /SET quantity_reserved = quantity_reserved - v_item\.quantity/);
  assert.match(cancelFunction, /quantity_reserved >= v_item\.quantity/);
  assert.doesNotMatch(cancelFunction, /SET quantity_on_hand\s*=/);
  assert.match(cancelFunction, /'finished_goods_release',\s*0,\s*-v_item\.quantity/);
  assert.match(migration, /inventory_transactions_finished_goods_release_once/);
  assert.match(cancelFunction, /SET released_quantity = released_quantity \+ v_release/);
  assert.match(cancelFunction, /'order_material_release', 0, -v_release/);
});

test("duplicate cancellation returns before release and dispatched orders are rejected", async () => {
  const { cancelFunction } = await lifecycleFunctions();
  const cancelledReturn = cancelFunction.indexOf("RETURN p_order_id", cancelFunction.indexOf("IF v_status = 'cancelled'"));
  const finishedGoodsRelease = cancelFunction.indexOf("'finished_goods_release'");
  const rejectedStatuses = cancelFunction.indexOf("ELSIF v_status NOT IN ('pending', 'processing')");

  assert.ok(cancelledReturn > cancelFunction.indexOf("IF v_status = 'cancelled'"));
  assert.ok(finishedGoodsRelease > cancelledReturn);
  assert.ok(rejectedStatuses > cancelFunction.indexOf("IF v_status = 'ready' THEN"));
  assert.match(cancelFunction, /Only undispatched stock-backed orders can be cancelled from ready/);
});

test("stock-backed ready orders create one matching customer notification", async () => {
  const { placeFunction } = await lifecycleFunctions();
  const duplicateReturn = placeFunction.indexOf("RETURN v_order_id");
  const notificationInsert = placeFunction.indexOf("INSERT INTO public.notifications");

  assert.ok(duplicateReturn >= 0);
  assert.ok(notificationInsert > duplicateReturn);
  assert.match(placeFunction, /'order_ready', 'Order ready'/);
  assert.match(placeFunction, /'Your order is ready for dispatch\.'/);
  assert.match(placeFunction, /WHERE n\.order_id = o\.id\s+AND n\.notification_type = 'order_ready'/);
  assert.match(placeFunction, /SET status = 'ready'/);
});

test("cancellation and ready notification writes remain in atomic RPCs", async () => {
  const { cancelFunction, placeFunction } = await lifecycleFunctions();

  assert.doesNotMatch(cancelFunction, /EXCEPTION\s+WHEN/i);
  assert.doesNotMatch(placeFunction, /EXCEPTION\s+WHEN/i);
  assert.ok(
    cancelFunction.indexOf("INSERT INTO public.inventory_transactions")
      < cancelFunction.indexOf("SET status = 'cancelled'")
  );
  assert.ok(
    placeFunction.indexOf("INSERT INTO public.inventory_transactions")
      < placeFunction.indexOf("INSERT INTO public.notifications")
  );
  assert.ok(
    placeFunction.indexOf("INSERT INTO public.notifications")
      < placeFunction.lastIndexOf("RETURN v_order_id")
  );
});
