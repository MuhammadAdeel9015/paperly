import assert from "node:assert/strict";
import { createServer } from "node:http";
import { after, before, test } from "node:test";
import apiHandler from "../api/dispatch.js";

let server;
let baseUrl;
let supabaseStub;
let rpcCalls = [];
let deliveryFeeRpcCalls = 0;
let deliveryFeeRpcValue = 150;
let profileRole = "admin";
const userId = "11111111-1111-4111-8111-111111111111";
const purchaseOrderId = "22222222-2222-4222-8222-222222222222";
const receiptId = "33333333-3333-4333-8333-333333333333";
const orderId = "66666666-6666-4666-8666-666666666666";

before(async () => {
  supabaseStub = createServer(async (request, response) => {
    if (request.url === "/auth/v1/user") {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify({ id: userId, email: "admin@example.test" }));
      return;
    }

    if (request.url.startsWith("/rest/v1/profiles?")) {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify([{
        id: userId,
        full_name: "Test Admin",
        phone: null,
        role: profileRole,
        disabled_at: null
      }]));
      return;
    }

    if (request.url === "/rest/v1/rpc/product_catalog") {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify([
        { id: "in-stock", sku: "P-001", name: "In-stock product", available_quantity: 4 },
        { id: "out-of-stock", sku: "P-002", name: "Out-of-stock product", available_quantity: 0 },
        { id: "boolean-stock", sku: "P-003", name: "Boolean stock product", is_available: true },
        { id: "boolean-out", sku: "P-004", name: "Boolean out product", is_available: false, available_quantity: 5 }
      ]));
      return;
    }

    if (request.url === "/rest/v1/rpc/customer_delivery_fee") {
      deliveryFeeRpcCalls += 1;
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify(deliveryFeeRpcValue));
      return;
    }

    if (request.url === "/rest/v1/rpc/post_goods_receipt") {
      let body = "";
      for await (const chunk of request) body += chunk;
      rpcCalls.push(JSON.parse(body));
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify(receiptId));
      return;
    }

    if (request.url === "/rest/v1/rpc/place_customer_order") {
      let body = "";
      for await (const chunk of request) body += chunk;
      rpcCalls.push(JSON.parse(body));
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify(orderId));
      return;
    }

    response.writeHead(404);
    response.end();
  }).listen(0);
  await new Promise((resolve, reject) => {
    supabaseStub.once("listening", resolve);
    supabaseStub.once("error", reject);
  });
  process.env.SUPABASE_URL = `http://127.0.0.1:${supabaseStub.address().port}`;
  process.env.SUPABASE_ANON_KEY = "test-anon-key";

  server = createServer(apiHandler).listen(0);
  await new Promise((resolve, reject) => {
    server.once("listening", resolve);
    server.once("error", reject);
  });

  const address = server.address();
  baseUrl = `http://127.0.0.1:${address.port}`;
});

after(async () => {
  for (const activeServer of [server, supabaseStub]) {
    if (!activeServer) continue;
    await new Promise((resolve, reject) => {
      activeServer.close(error => {
        if (error) reject(error);
        else resolve();
      });
    });
  }
});

test("Vercel health function returns a minimal healthy response", async () => {
  const response = await fetch(`${baseUrl}/api/v1/health`);

  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { status: "ok" });
});

test("auth profile route remains protected when no bearer token is supplied", async () => {
  const response = await fetch(`${baseUrl}/api/v1/auth/me`);

  assert.equal(response.status, 401);
  assert.deepEqual(await response.json(), { error: "Sign in to continue." });
});

test("unknown API routes return a JSON 404", async () => {
  const response = await fetch(`${baseUrl}/api/v1/not-implemented`);

  assert.equal(response.status, 404);
  assert.deepEqual(await response.json(), { error: "Not found" });
});

test("catalog returns boolean availability without exposing stock quantities", async () => {
  const response = await fetch(`${baseUrl}/api/v1/catalog`);

  assert.equal(response.status, 200);
  const products = await response.json();
  assert.deepEqual(products.map(product => product.is_available), [true, false, true, false]);
  assert.ok(products.every(product => !Object.hasOwn(product, "available_quantity")));
});

test("public delivery pricing comes from the server configuration", async () => {
  const initialRpcCalls = deliveryFeeRpcCalls;
  const response = await fetch(`${baseUrl}/api/v1/delivery-fee`);

  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { deliveryFeePkr: 150 });
  assert.equal(deliveryFeeRpcCalls, initialRpcCalls + 1);
});

test("public delivery pricing rejects a value that disagrees with checkout pricing", async () => {
  deliveryFeeRpcValue = 0;
  try {
    const response = await fetch(`${baseUrl}/api/v1/delivery-fee`);

    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "Delivery pricing is unavailable." });
  } finally {
    deliveryFeeRpcValue = 150;
  }
});

test("nested admin overview route reaches Express and remains auth-protected", async () => {
  const response = await fetch(`${baseUrl}/api/v1/admin/overview`);

  assert.equal(response.status, 401);
  assert.deepEqual(await response.json(), { error: "Sign in to continue." });
});

test("admin and customer APIs reject unauthenticated requests", async () => {
  const paths = [
    "/api/v1/admin/inventory",
    "/api/v1/customer/orders",
    "/api/v1/employee/tasks"
  ];

  for (const path of paths) {
    const response = await fetch(`${baseUrl}${path}`);
    assert.equal(response.status, 401, `${path} should require authentication`);
    assert.deepEqual(await response.json(), { error: "Sign in to continue." });
  }

  const adjustmentResponse = await fetch(`${baseUrl}/api/v1/admin/inventory/adjustments`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{}"
  });
  assert.equal(adjustmentResponse.status, 401);
  assert.deepEqual(await adjustmentResponse.json(), { error: "Sign in to continue." });
});

async function postGoodsReceipt(body) {
  return fetch(`${baseUrl}/api/v1/admin/purchase-orders/${purchaseOrderId}/receive`, {
    method: "POST",
    headers: {
      Authorization: "Bearer test-access-token",
      "Content-Type": "application/json"
    },
    body: JSON.stringify({
      requestKey: "44444444-4444-4444-8444-444444444444",
      lines: [{ purchaseOrderItemId: "55555555-5555-4555-8555-555555555555" }],
      ...body
    })
  });
}

test("goods receipt accepts a 200-character reference and forwards it unchanged", async () => {
  rpcCalls = [];
  const reference = ` ${"x".repeat(198)} `;
  const response = await postGoodsReceipt({ supplierDeliveryReference: reference });

  assert.equal(response.status, 201);
  assert.deepEqual(await response.json(), { receiptId });
  assert.equal(rpcCalls.length, 1);
  assert.equal(rpcCalls[0].p_supplier_delivery_reference, reference);
});

test("goods receipt rejects references over 200 characters without calling the RPC", async () => {
  rpcCalls = [];
  const response = await postGoodsReceipt({ supplierDeliveryReference: "x".repeat(201) });

  assert.equal(response.status, 400);
  assert.deepEqual(await response.json(), {
    error: "Supplier delivery reference must be 200 characters or fewer."
  });
  assert.equal(rpcCalls.length, 0);
});

test("goods receipt supports null and omitted references", async () => {
  for (const body of [
    { supplierDeliveryReference: null },
    {}
  ]) {
    rpcCalls = [];
    const response = await postGoodsReceipt(body);

    assert.equal(response.status, 201);
    assert.deepEqual(await response.json(), { receiptId });
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].p_supplier_delivery_reference, null);
  }
});

async function postCustomerOrder(shippingAddress) {
  profileRole = "customer";
  try {
    return await fetch(`${baseUrl}/api/v1/customer/orders`, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-access-token",
        "Content-Type": "application/json"
      },
      body: JSON.stringify({
        items: [{ productId: "77777777-7777-4777-8777-777777777777", quantity: 1 }],
        requestKey: "88888888-8888-4888-8888-888888888888",
        shippingAddress
      })
    });
  } finally {
    profileRole = "admin";
  }
}

test("customer checkout accepts omitted or null postal codes and trims valid strings", async () => {
  for (const [postalCode, expected] of [
    [undefined, null],
    [null, null],
    [" 12345 ", "12345"]
  ]) {
    rpcCalls = [];
    const shippingAddress = { address_line1: "  Main Street  ", city: "  Lahore  " };
    if (postalCode !== undefined) shippingAddress.postal_code = postalCode;

    const response = await postCustomerOrder(shippingAddress);

    assert.equal(response.status, 201);
    assert.deepEqual(await response.json(), { id: orderId });
    assert.equal(rpcCalls.length, 1);
    assert.deepEqual(rpcCalls[0].p_shipping_address, {
      address_line1: "Main Street",
      city: "Lahore",
      postal_code: expected
    });
  }
});

test("customer checkout rejects non-string and malformed supplied postal codes before RPC", async () => {
  for (const postalCode of [12345, false, {}, "1234", "１２３４５"]) {
    rpcCalls = [];
    const response = await postCustomerOrder({
      address_line1: "Main Street",
      city: "Lahore",
      postal_code: postalCode
    });

    assert.equal(response.status, 400);
    assert.equal(rpcCalls.length, 0);
    const payload = await response.json();
    assert.match(payload.error, postalCode === 12345 || typeof postalCode !== "string"
      ? /Postal code must be a string/
      : /Postal code must be exactly 5 digits/);
  }
});
