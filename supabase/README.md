# Supabase setup and initial administrator

The SQL files in `migrations/` define the first-release schema, RLS policies,
workflow RPCs, and inventory adjustment operation. Check the target project's
migration history and apply only pending migrations. Review each new migration
and test it against a disposable PostgreSQL database before applying it to the
intended project.

The `20261119123500_wastage_integrity_followup.sql` migration checks existing
wastage/ledger pairs before adding protection against transaction reassignment.
Resolve any preflight error by reviewing the affected records; do not bypass the
check or rewrite migration history.

`20261119124000_factory_workflows.sql` supplies transactional order placement
and transitions, material reservation/consumption/wastage, task progress,
purchasing and goods-receipt operations, dashboard metrics, notifications, and
the public catalog RPC. `20261119125000_inventory_adjustments.sql` provides an
admin-only, idempotent, audited adjustment RPC with weighted-average valuation.
Business writes for these workflows should use the RPCs rather than direct
table writes.

`20261201165327_customer_delivery_fee_pkr_150.sql` adds the confirmed PKR 150
delivery fee to server-side order pricing and records it separately from the
subtotal. Existing orders retain a zero delivery fee.

`20261202125905_customer_delivery_fee_rpc.sql` exposes the same PKR 150 through
the `customer_delivery_fee()` RPC for the customer storefront. Apply these
migrations in order before deploying the matching customer-store API and UI
changes. If the pricing migration is already recorded as applied, apply only
the new RPC migration.

`20261202181300_customer_order_stock_reservation.sql` extends the inventory
ledger for finished-goods reservations and makes customer order placement lock,
validate, and reserve available stock atomically. It keeps server-side product
pricing and the PKR 150 fee; successfully reserved orders become ready for the
existing dispatch workflow. Check the target project's migration history and
apply this migration only if it is pending.

`20261202182600_stock_order_cancellation_notifications.sql` allows
`cancel_order()` to cancel a ready order only when each item has an outstanding
customer stock reservation and no dispatch or production history. It releases
reserved quantities without changing on-hand stock, records
`finished_goods_release` ledger entries, and sends the existing `order_ready`
notification during stock-backed checkout. Cancellation and notification
writes are part of their respective RPC transactions. Apply only if this
migration is pending in the target project's migration history.

## Initial administrator provisioning

Public Auth sign-up always creates a `customer` profile. The signup metadata is
used only for the display name; it cannot set the profile role. There is no
public API or client-side operation that promotes a user.

To establish the first administrator:

1. Create and verify the intended administrator account using a trusted
   Supabase project owner account.
2. Confirm that the account's UUID belongs to the intended person.
3. In the trusted Supabase SQL editor, promote that one account with a reviewed,
   one-time statement, replacing the placeholder with the verified UUID:

   ```sql
   UPDATE public.profiles
   SET role = 'admin', updated_at = now()
   WHERE id = '<verified-auth-user-uuid>'
     AND role = 'customer';
   ```

4. Confirm exactly one row was updated. Do not expose the SQL editor, database
   credentials, or service-role credentials to application users.

Subsequent employee and administrator provisioning must be restricted to a
trusted admin workflow. Never put a Supabase service-role key in browser code.

Setting `profiles.disabled_at` blocks database access through the RLS policies;
it does not revoke or invalidate an already-issued Supabase Auth token. Token
revocation, banning, or session expiry must be handled separately by the trusted
Auth administration workflow. APIs using a service-role client must also check
the account's active status because service-role access bypasses RLS.

## Workflow guarantees and remaining validation

The workflow migration recomputes order totals from current server-side prices,
requires one task assignment per order item, locks and reserves raw materials
when processing starts, and performs task, inventory, order-history, purchase,
and goods-receipt writes inside database transactions. Idempotency keys protect
customer orders, purchase orders, receipts, wastage/consumption, and inventory
adjustments. Cancellation releases remaining reservations; it does not pretend
that already-consumed or wasted material can be returned to stock.

Before production use, validate the migrations and RPC behavior on PostgreSQL,
including concurrent retries, cancellation after material use, decimal rounding,
weighted-average valuation, and all status transitions. Confirm the chosen
over-receipt policy and business rules for payment collection and shipping.
No PostgreSQL runtime validation, Supabase project connection, migration
application, or Vercel deployment has been completed by this workspace.

For local development, install dependencies with `npm ci`, configure the
variables listed in the root `.env.example` without committing their values,
then run `npm start`. The local server listens on `127.0.0.1:3000` by default.
Vercel serves the existing HTML/CSS/JavaScript files and routes `/api/v1/*`
through the single `api/v1/[...path].js` Express function; set the same
environment-variable names in the Vercel project settings before deployment.

## Environment variables

See the root `.env.example` for variable names. Supply values through local
environment configuration or the hosting provider's secret settings; do not
commit populated environment files.
