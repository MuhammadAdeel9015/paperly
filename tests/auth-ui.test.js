import assert from "node:assert/strict";
import path from "node:path";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = file => readFile(path.join(root, file), "utf8");

test("admin and customer sign-in forms keep their controls separate", async () => {
  const index = await read("index.html");
  const adminForm = index.match(/<form id="login-form"[\s\S]*?<\/form>/)?.[0];
  const customerForm = index.match(/<form id="customer-login-form"[\s\S]*?<\/form>/)?.[0];
  const signupForm = index.match(/<form id="signup-form"[\s\S]*?<\/form>/)?.[0];

  assert.ok(adminForm, "admin sign-in form should remain");
  assert.match(adminForm, /Admin Sign in/);
  assert.match(adminForm, /id="login-email"/);
  assert.match(adminForm, /id="login-password"/);
  assert.doesNotMatch(adminForm, /forgot-password|google/i);

  assert.ok(customerForm, "customer sign-in form should exist");
  assert.match(customerForm, /id="customer-login-email"/);
  assert.match(customerForm, /id="customer-login-password"/);
  assert.match(customerForm, /id="forgot-password"/);
  assert.match(customerForm, /id="google-sign-in"/);

  assert.ok(signupForm, "customer account creation form should remain");
  assert.match(signupForm, /id="signup-name"/);
  assert.match(signupForm, /id="signup-email"/);
  assert.match(signupForm, /id="signup-password"/);
});

test("customer recovery and Google OAuth use customer-only selectors and secure role provisioning", async () => {
  const frontend = await read("assets/app.js");
  const initialization = frontend.match(/function initAuthentication\(\) \{[\s\S]*?\n\}/)?.[0];
  const googleHandler = initialization?.match(
    /byId\("google-sign-in"\)\?\.addEventListener\("click", async \(\) => \{[\s\S]*?\n  \}\);/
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
  assert.match(initialization, /byId\("forgot-password"\)[\s\S]*?byId\("customer-login-email"\)/);
  assert.match(initialization, /byId\("google-sign-in"\)[\s\S]*?signInWithOAuth\(\{\s*provider: "google"/);
  assert.ok(googleHandler, "Google OAuth should have a dedicated customer handler");
  assert.doesNotMatch(googleHandler, /\brole\s*:/);
  assert.ok(profileTrigger, "new auth users should use the existing customer profile trigger");
  assert.match(profileTrigger, /INSERT INTO public\.profiles \(id, full_name, role\)[\s\S]*?'customer'/);
  assert.doesNotMatch(profileTrigger, /raw_user_meta_data\s*->>\s*'role'/);
});
