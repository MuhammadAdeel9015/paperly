# Paperly — Register Manufacturing Factory Frontend

A responsive, multi-portal frontend concept based on the supplied SRS:
- Customer storefront
- Admin dashboard
- Employee workspace
- Responsive layouts and CSS 3D/floating animations

## Run locally
1. Run `npm ci`.
2. Configure the variables listed in `.env.example` for your Supabase project.
3. Apply the Supabase migrations to that project.
4. Run `npm start` and open `http://127.0.0.1:3000`.

## Important
This project is a plain HTML, CSS, and JavaScript application backed by Supabase and Express APIs. It does not use PHP or MySQL. A configured Supabase project with the migrations applied is required for live authentication, catalog, checkout, inventory, and reporting.

The customer storefront uses the Supabase-backed catalog and checkout in this
repository. The `supabase/migrations/20261201165327_customer_delivery_fee_pkr_150.sql`
migration sets the confirmed PKR 150 delivery fee for server-calculated orders.
The follow-up `supabase/migrations/20261202125905_customer_delivery_fee_rpc.sql`
migration exposes that same fee to the storefront. Apply the migrations in order
before deploying the matching customer checkout. The
`supabase/migrations/20261202181300_customer_order_stock_reservation.sql`
migration adds atomic finished-goods stock reservation to customer order
placement; apply it only if it is still pending in the target project's
migration history. The follow-up
`supabase/migrations/20261202182600_stock_order_cancellation_notifications.sql`
migration enables safe cancellation of undispatched stock-backed orders and
adds their ready notification.

## Technology
HTML5, CSS3, JavaScript and Bootstrap 5.3 CDN. The design uses CSS 3D transforms and animations; no heavy 3D library is required.
