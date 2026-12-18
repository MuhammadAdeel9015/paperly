import assert from "node:assert/strict";
import path from "node:path";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = file => readFile(path.join(root, file), "utf8");

test("the public entry page contains only the admin and customer portal cards", async () => {
  const index = await read("index.html");

  assert.equal((index.match(/class="portal-card"/g) || []).length, 2);
  assert.match(index, /<a href="admin-login\.html" class="portal-card">[\s\S]*?Admin \/ Management Portal/);
  assert.match(index, /<a href="customer-login\.html" class="portal-card">[\s\S]*?Customer \/ Online Store/);
  assert.doesNotMatch(index, /<form\b|account-access|employee\.html/);
});

test("admin authentication stays on its separate sign-in page", async () => {
  const adminPage = await read("admin-login.html");
  const adminForm = adminPage.match(/<form id="login-form"[\s\S]*?<\/form>/)?.[0];

  assert.ok(adminForm, "admin sign-in form should remain");
  assert.match(adminForm, /id="login-email"/);
  assert.match(adminForm, /id="login-password"/);
  assert.doesNotMatch(adminForm, /forgot-password|google/i);
  assert.doesNotMatch(adminPage, /customer-login-form|signup-form|google-sign-in|forgot-password/);
});

test("customer login, signup, and recovery are separate switchable forms", async () => {
  const customerPage = await read("customer-login.html");
  const customerForm = customerPage.match(/<form id="customer-login-form"[\s\S]*?<\/form>/)?.[0];
  const signupForm = customerPage.match(/<form id="signup-form"[\s\S]*?<\/form>/)?.[0];
  const recoveryForm = customerPage.match(/<form id="recovery-form"[\s\S]*?<\/form>/)?.[0];

  assert.ok(customerForm, "customer sign-in form should exist");
  assert.match(customerForm, /id="customer-login-email"/);
  assert.match(customerForm, /id="customer-login-password"/);
  assert.match(customerForm, /id="forgot-password"/);
  assert.match(customerForm, /id="google-sign-in"/);
  assert.match(customerForm, /id="show-customer-signup"/);
  assert.ok(signupForm, "customer account creation form should exist");
  assert.match(signupForm, /\shidden>/);
  assert.match(signupForm, /id="signup-name"/);
  assert.match(signupForm, /id="signup-email"/);
  assert.match(signupForm, /id="signup-password"/);
  assert.match(signupForm, /id="show-customer-login-from-signup"/);
  assert.ok(recoveryForm, "password recovery form should exist");
  assert.match(recoveryForm, /\shidden>/);
  assert.match(recoveryForm, /id="new-password"/);
});

test("auth handlers keep redirects, customer-only controls, and secure role provisioning", async () => {
  const frontend = await read("assets/app.js");
  const initialization = frontend.match(/function initAuthentication\(\) \{[\s\S]*?\n\}/)?.[0];
  const googleHandler = initialization?.match(
    /byId\("google-sign-in"\)\?\.addEventListener\("click", async \(\) => \{[\s\S]*?\n  \}\);/
  )?.[0];
  const signupHandler = initialization?.match(
    /signup\?\.addEventListener\("submit", async event => \{[\s\S]*?\n  \}\);/
  )?.[0];
  const provisioning = await read("supabase/migrations/20261119121000_initial_rls.sql");
  const profileTrigger = provisioning.match(
    /CREATE OR REPLACE FUNCTION public\.create_customer_profile_for_auth_user\(\)[\s\S]*?\n\$\$;/
  )?.[0];

  assert.ok(initialization, "authentication initialization should exist");
  assert.match(initialization, /byId\("login-email"\)\.value\.trim\(\)/);
  assert.match(initialization, /byId\("login-password"\)\.value/);
  assert.match(initialization, /byId\("customer-login-email"\)\.value\.trim\(\)/);
  assert.match(initialization, /byId\("customer-login-password"\)\.value/);
  assert.match(initialization, /show-customer-signup/);
  assert.match(initialization, /show-customer-login-from-signup/);
  assert.match(initialization, /show-customer-login-from-recovery/);
  assert.match(initialization, /byId\("forgot-password"\)[\s\S]*?byId\("customer-login-email"\)/);
  assert.match(initialization, /resetPasswordForEmail\(email,\s*\{\s*redirectTo: new URL\("customer-login\.html"/);
  assert.match(initialization, /byId\("google-sign-in"\)[\s\S]*?signInWithOAuth\(\{\s*provider: "google"/);
  assert.match(initialization, /redirectTo: new URL\("customer-login\.html"/);
  assert.ok(signupHandler, "public customer registration should keep its handler");
  assert.doesNotMatch(signupHandler, /emailRedirectTo|\brole\s*:/);
  assert.match(signupHandler, /if \(!data\.session\)/);
  assert.ok(googleHandler, "Google OAuth should have a dedicated customer handler");
  assert.doesNotMatch(googleHandler, /\brole\s*:/);
  assert.match(frontend, /async function navigateForAdminUser\(\)[\s\S]*?profile\?\.role !== "admin"[\s\S]*?location\.replace\("admin\.html"\)/);
  assert.match(frontend, /async function navigateForCustomerUser\(\)[\s\S]*?profile\?\.role !== "customer"[\s\S]*?location\.replace\("customer\.html"\)/);
  assert.match(initialization, /customerLogin\?\.addEventListener\("submit"[\s\S]*?await navigateForCustomerUser\(\)/);
  assert.match(signupHandler, /await navigateForCustomerUser\(\)/);
  assert.match(initialization, /login\?\.addEventListener\("submit"[\s\S]*?await navigateForAdminUser\(\)/);
  assert.match(initialization, /page === "customer-login\.html" && role === "customer"[\s\S]*?location\.replace\("customer\.html"\)/);
  assert.doesNotMatch(initialization, /destinationForRole\(result\.profile\.role\)/);
  assert.ok(profileTrigger, "new auth users should use the existing customer profile trigger");
  assert.match(profileTrigger, /INSERT INTO public\.profiles \(id, full_name, role\)[\s\S]*?'customer'/);
  assert.doesNotMatch(profileTrigger, /raw_user_meta_data\s*->>\s*'role'/);
});
