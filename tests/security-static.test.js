import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = file => readFile(path.join(root, file), "utf8");

test("service-role credentials are not referenced by browser files", async () => {
  const files = ["index.html", "admin.html", "employee.html", "customer.html", "assets/app.js"];
  const contents = await Promise.all(files.map(read));
  assert.doesNotMatch(contents.join("\n"), /SUPABASE_SERVICE_ROLE_KEY|service_role/i);
});

test("Vercel sends the API subtree to one Express function", async () => {
  const config = JSON.parse(await read("vercel.json"));

  assert.deepEqual(config.rewrites, [
    { source: "/api/v1/:path*", destination: "/api/dispatch" }
  ]);
  assert.match(await read("api/dispatch.js"), /export default app/);
  await assert.rejects(() => read("api/v1/[...path].js"), { code: "ENOENT" });
});

test("public signup submits display data only, never an application role", async () => {
  const frontend = await read("assets/app.js");
  const signup = frontend.match(/auth\.signUp\(\{[\s\S]*?\n\s*\}\);/);
  assert.ok(signup, "customer signup flow should use Supabase Auth");
  assert.match(signup[0], /data:\s*\{\s*full_name:/);
  assert.doesNotMatch(signup[0], /\brole\s*:/);
});

test("workspace guard sends signed-out users to account access and still rejects other roles", async () => {
  const frontend = await read("assets/app.js");
  const guard = frontend.match(/async function requireWorkspaceRole\(role\) \{[\s\S]*?\n\}/)?.[0];
  const index = await read("index.html");

  assert.ok(guard, "workspace role guard should exist");
  assert.equal((guard.match(/location\.replace\("index\.html#account-access"\)/g) || []).length, 2);
  assert.match(guard, /if \(!result \|\| result\.profile\.role !== role\)/);
  assert.match(guard, /return null;/);
  assert.match(index, /<section[^>]*id="account-access"/);
  assert.match(index, /<form id="login-form"/);
});

test("customer checkout accepts product ids and quantities, not browser prices", async () => {
  const routes = await read("src/server/routes.js");
  const workflow = await read("supabase/migrations/20261119124000_factory_workflows.sql");
  assert.match(routes, /product_id:\s*item\?\.productId,\s*quantity:\s*item\?\.quantity/);
  assert.match(workflow, /SELECT p\.unit_price, p\.name/);
  assert.doesNotMatch(workflow, /v_item->>'unit_price'/);
});

test("inventory adjustments are admin-only, idempotent, and preserve reserved stock", async () => {
  const migration = await read("supabase/migrations/20261119125000_inventory_adjustments.sql");
  assert.match(migration, /SECURITY DEFINER\s+SET search_path = ''\s+SET row_security = off/);
  assert.match(migration, /current_app_role\(\) IS DISTINCT FROM 'admin'/);
  assert.match(migration, /pg_advisory_xact_lock/);
  assert.match(migration, /v_new_quantity < v_balance\.quantity_reserved/);
  assert.match(migration, /REVOKE ALL ON FUNCTION public\.adjust_inventory_balance/);
});

test("customer auth signs in immediately after signup without email verification and preserves Google OAuth", async () => {
  const frontend = await read("assets/app.js");
  const index = await read("index.html");
  assert.doesNotMatch(index, /resend-verification|Resend verification email/i);
  assert.match(index, /id="google-sign-in"/);
  assert.doesNotMatch(frontend, /auth\.resend|verification email|email not confirmed/i);
  assert.match(frontend, /if \(data\.session\) \{[\s\S]*?await navigateForSignedInUser\(\)/);
  assert.match(frontend, /Account created\. You can now sign in\./);
  assert.match(frontend, /auth\.signInWithOAuth\(\{[\s\S]*?provider:\s*"google"/);
  assert.match(frontend, /This email may already have an account/);
});
