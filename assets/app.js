import { createClient } from "https://esm.sh/@supabase/supabase-js@2.119.1";

const API = "/api/v1";
const CART_KEY = "paperly-cart-v1";
const EXPECTED_DELIVERY_FEE_PKR = 150;
let clientPromise;
let currentUser;
let currentProfile;
let catalog = [];
let cart = readCart();
let deliveryFeePkr = null;
let selectedDetailProduct = null;
let activeAdminResource = "orders";
let pendingCheckoutRequestKey = null;
let pendingCheckoutSignature = null;
let orderTrackingChannel = null;
let orderTrackingTimer = null;
let orderTrackingUserId = null;
let orderTrackingSession = 0;
let orderTrackingActive = false;
let customerAuthUserId = null;
let customerAuthGeneration = 0;
let customerProfileSyncGeneration = -1;
let customerAuthStateSubscriptionPromise = null;
let customerOrdersRequestSequence = 0;
let customerOrderRefreshErrorReported = false;

class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function byId(id) {
  return document.getElementById(id);
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined && text !== null) node.textContent = String(text);
  return node;
}

function setText(id, value) {
  const node = byId(id);
  if (node) node.textContent = value == null || value === "" ? "—" : String(value);
}

function setStatus(id, message, isError = false) {
  const node = byId(id);
  if (!node) return;
  node.textContent = message;
  node.classList.toggle("text-danger", isError);
  node.classList.toggle("text-muted", !isError);
}

function showMessage(message, isError = false) {
  let toast = byId("paperly-toast");
  if (!toast) {
    toast = element("div");
    toast.id = "paperly-toast";
    Object.assign(toast.style, {
      position: "fixed",
      bottom: "24px",
      right: "24px",
      zIndex: "9999",
      background: "#25271f",
      color: "#fff",
      padding: "14px 22px",
      borderRadius: "8px",
      fontSize: "14px",
      boxShadow: "0 8px 30px rgba(0,0,0,.15)"
    });
    document.body.appendChild(toast);
  }
  toast.textContent = message;
  toast.style.background = isError ? "#8b2727" : "#25271f";
  toast.style.display = "block";
  clearTimeout(toast.hideTimer);
  toast.hideTimer = setTimeout(() => {
    toast.style.display = "none";
  }, 3500);
}

async function getClient() {
  if (!clientPromise) {
    clientPromise = (async () => {
      const response = await fetch(`${API}/config`);
      const config = await response.json();
      if (!response.ok) throw new Error(config.error || "Authentication is not configured.");
      if (!config.url || !config.anonKey) throw new Error("Supabase public configuration is incomplete.");
      return createClient(config.url, config.anonKey);
    })();
  }
  return clientPromise;
}

async function api(path, options = {}) {
  const headers = new Headers(options.headers || {});
  if (options.body !== undefined) headers.set("Content-Type", "application/json");
  try {
    const supabase = await getClient();
    const { data } = await supabase.auth.getSession();
    if (data.session?.access_token) {
      headers.set("Authorization", `Bearer ${data.session.access_token}`);
    }
  } catch (error) {
    if (path !== "/config") throw error;
  }

  const response = await fetch(`${API}${path}`, {
    ...options,
    headers,
    body: options.body === undefined ? undefined : JSON.stringify(options.body)
  });
  const contentType = response.headers.get("content-type") || "";
  const payload = contentType.includes("application/json")
    ? await response.json()
    : await response.text();
  if (!response.ok) {
    const message = payload && typeof payload === "object" ? payload.error : payload;
    throw new ApiError(response.status, message || "The request could not be completed.");
  }
  return payload;
}

async function getSignedInProfile() {
  const supabase = await getClient();
  const { data, error } = await supabase.auth.getSession();
  if (error) throw error;
  if (!data.session) return null;
  const sessionUserId = data.session.user?.id;
  const authGeneration = customerAuthGeneration;
  const result = await api("/auth/me");
  if (customerAuthStateSubscriptionPromise
    && (authGeneration !== customerAuthGeneration
      || customerAuthUserId !== sessionUserId
      || result.user?.id !== sessionUserId)) return null;
  currentUser = result.user;
  currentProfile = result.profile;
  return result;
}

function pageName() {
  return location.pathname.split("/").pop() || "index.html";
}

function destinationForRole(role) {
  if (role === "admin") return "admin.html";
  if (role === "employee") return "employee.html";
  if (role === "customer") return "customer.html";
  return null;
}

function loginPageForRole(role) {
  return role === "customer" ? "customer-login.html" : "admin-login.html";
}

async function navigateForAdminUser() {
  const result = await getSignedInProfile();
  if (result?.profile?.role !== "admin") {
    throw new Error("This account is not an administrator account. Please use the correct portal.");
  }
  location.replace("admin.html");
}

async function navigateForCustomerUser() {
  const result = await getSignedInProfile();
  if (result?.profile?.role !== "customer") {
    throw new Error("This account is not a customer account. Please use a customer account to access the store.");
  }
  location.replace("customer.html");
}

function friendlyAuthError(error) {
  const message = String(error?.message || "").toLowerCase();
  if (message.includes("duplicate key")
    || message.includes("users_email_partial_key")
    || message.includes("already registered")
    || message.includes("database error saving new user")
    || error?.code === "23505") {
    return "This email may already have an account. Sign in or use Forgot password if you cannot access it.";
  }
  return error?.message || "Authentication could not be completed.";
}

function initAuthentication() {
  const login = byId("login-form");
  const customerLogin = byId("customer-login-form");
  const signup = byId("signup-form");
  const recovery = byId("recovery-form");
  const status = "auth-status";
  const setCustomerAuthView = view => {
    if (customerLogin) customerLogin.hidden = view !== "login";
    if (signup) signup.hidden = view !== "signup";
    if (recovery) recovery.hidden = view !== "recovery";
  };

  byId("show-customer-signup")?.addEventListener("click", () => setCustomerAuthView("signup"));
  byId("show-customer-login-from-signup")?.addEventListener("click", () => setCustomerAuthView("login"));
  byId("show-customer-login-from-recovery")?.addEventListener("click", () => setCustomerAuthView("login"));

  login?.addEventListener("submit", async event => {
    event.preventDefault();
    setStatus(status, "Signing in…");
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.signInWithPassword({
        email: byId("login-email").value.trim(),
        password: byId("login-password").value
      });
      if (error) throw error;
      await navigateForAdminUser();
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });

  customerLogin?.addEventListener("submit", async event => {
    event.preventDefault();
    setStatus(status, "Signing in…");
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.signInWithPassword({
        email: byId("customer-login-email").value.trim(),
        password: byId("customer-login-password").value
      });
      if (error) throw error;
      await navigateForCustomerUser();
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });

  signup?.addEventListener("submit", async event => {
    event.preventDefault();
    setStatus(status, "Creating your customer account…");
    try {
      const supabase = await getClient();
      const { data, error } = await supabase.auth.signUp({
        email: byId("signup-email").value.trim(),
        password: byId("signup-password").value,
        options: {
          data: { full_name: byId("signup-name").value.trim() }
        }
      });
      if (error) throw error;
      if (!data.session) {
        throw new Error("Automatic sign-in did not complete. Try signing in, or use Forgot password if you already have an account.");
      }
      await navigateForCustomerUser();
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });

  byId("google-sign-in")?.addEventListener("click", async () => {
    setStatus(status, "Connecting to Google…");
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.signInWithOAuth({
        provider: "google",
        options: { redirectTo: new URL("customer-login.html", location.href).toString() }
      });
      if (error) throw error;
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });

  byId("forgot-password")?.addEventListener("click", async () => {
    const email = byId("customer-login-email")?.value.trim();
    if (!email) {
      setStatus(status, "Enter your email address first.", true);
      return;
    }
    setStatus(status, "Sending a password reset email…");
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.resetPasswordForEmail(email, {
        redirectTo: new URL("customer-login.html", location.href).toString()
      });
      if (error) throw error;
      setStatus(status, "If an account exists for that address, a password reset link has been sent.");
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });
  recovery?.addEventListener("submit", async event => {
    event.preventDefault();
    setStatus(status, "Updating your password…");
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.updateUser({ password: byId("new-password").value });
      if (error) throw error;
      setCustomerAuthView("login");
      setStatus(status, "Password updated. You can now sign in.");
    } catch (error) {
      setStatus(status, friendlyAuthError(error), true);
    }
  });

  getClient()
    .then(supabase => supabase.auth.getSession())
    .then(({ data }) => {
      if (data.session && location.hash.includes("type=recovery") && recovery) {
        setCustomerAuthView("recovery");
        setStatus(status, "Choose a new password for your account.");
      }
    })
    .catch(error => setStatus(status, error.message, true));

  getSignedInProfile()
    .then(result => {
      if (!result
        || !["admin-login.html", "customer-login.html"].includes(pageName())
        || (recovery && location.hash.includes("type=recovery"))) return;

      const page = pageName();
      const role = result.profile?.role;
      if (page === "admin-login.html" && role === "admin") {
        location.replace("admin.html");
      } else if (page === "customer-login.html" && role === "customer") {
        location.replace("customer.html");
      } else if (page === "customer-login.html") {
        setStatus(status, "This account is not a customer account. Please use a customer account to access the store.", true);
      } else if (page === "admin-login.html") {
        setStatus(status, "This account is not an administrator account. Please use the correct portal.", true);
      }
    })
    .catch(() => {});
}

function initLogout() {
  byId("logout-button")?.addEventListener("click", async event => {
    event.preventDefault();
    try {
      const supabase = await getClient();
      const { error } = await supabase.auth.signOut();
      if (error) throw error;
      stopCustomerOrderTracking();
      location.replace("index.html");
    } catch (error) {
      showMessage(friendlyAuthError(error), true);
    }
  });
}

async function requireWorkspaceRole(role) {
  try {
    const result = await getSignedInProfile();
    if (!result || result.profile.role !== role) {
      location.replace(loginPageForRole(role));
      return null;
    }
    return result;
  } catch {
    location.replace(loginPageForRole(role));
    return null;
  }
}

function money(value) {
  const amount = Number(value);
  return Number.isFinite(amount)
    ? `PKR ${amount.toLocaleString("en-PK", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`
    : "PKR —";
}

function initials(name) {
  return String(name || "P")
    .trim()
    .split(/\s+/)
    .slice(0, 2)
    .map(part => part[0] || "")
    .join("")
    .toUpperCase();
}

function relationText(value) {
  if (Array.isArray(value)) return value.map(relationText).join(", ");
  if (value && typeof value === "object") {
    return value.full_name || value.name || value.employee_number || value.order_number || "";
  }
  return value == null ? "" : String(value);
}

function clearAndAppend(parent, ...children) {
  parent.replaceChildren(...children);
}

function makeTable(headers, rows, rowRenderer) {
  const table = element("table", "table align-middle");
  const thead = element("thead");
  const headerRow = element("tr");
  headers.forEach(header => headerRow.appendChild(element("th", "", header)));
  thead.appendChild(headerRow);
  const tbody = element("tbody");
  if (!rows.length) {
    const tr = element("tr");
    const td = element("td", "text-muted", "No records available.");
    td.colSpan = headers.length;
    tr.appendChild(td);
    tbody.appendChild(tr);
  } else {
    rows.forEach(row => tbody.appendChild(rowRenderer(row)));
  }
  table.append(thead, tbody);
  return table;
}

function statusPill(status) {
  const normalized = String(status || "unknown").toLowerCase();
  const className = ["pending", "processing", "delivered"].includes(normalized)
    ? normalized
    : normalized === "ready" || normalized === "completed" || normalized === "received"
      ? "delivered"
      : "pending";
  return element("span", `status-pill ${className}`, String(status || "Unknown").replaceAll("_", " "));
}

function readCart() {
  try {
    const parsed = JSON.parse(localStorage.getItem(CART_KEY) || "[]");
    return Array.isArray(parsed)
      ? parsed.filter(item => typeof item.productId === "string"
        && Number.isInteger(item.quantity) && item.quantity > 0)
      : [];
  } catch {
    return [];
  }
}

function saveCart() {
  localStorage.setItem(CART_KEY, JSON.stringify(cart));
}

function initCustomerStore() {
  if (!byId("product-grid")) return;
  initCustomerOrderAuthTracking();
  byId("product-search")?.addEventListener("input", renderCatalog);
  byId("category-filter")?.addEventListener("change", renderCatalog);
  byId("checkout-button")?.addEventListener("click", checkout);
  byId("product-detail-close")?.addEventListener("click", closeProductDetails);
  const productDetailDialog = byId("product-detail-dialog");
  productDetailDialog?.addEventListener("click", event => {
    if (event.target === event.currentTarget) closeProductDetails();
  });
  productDetailDialog?.addEventListener("cancel", event => {
    event.preventDefault();
    closeProductDetails();
  });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && productDetailDialog?.open) {
      event.preventDefault();
      closeProductDetails();
    }
  });
  byId("product-detail-decrease")?.addEventListener("click", () => updateDetailQuantity(-1));
  byId("product-detail-increase")?.addEventListener("click", () => updateDetailQuantity(1));
  byId("product-detail-add")?.addEventListener("click", addDetailProductToCart);
  window.addEventListener("pagehide", stopCustomerOrderTracking);
  window.addEventListener("pageshow", handleCustomerPageShow);
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible" && currentUser?.id) {
      loadCustomerOrders(false).catch(() => reportCustomerOrderRefreshError());
    }
  });
  renderCart();
  loadCustomerPage().catch(error => {
    const grid = byId("product-grid");
    if (grid) grid.replaceChildren(element("p", "text-danger", error.message));
    setStatus("checkout-status", "The catalog is unavailable. Try again later.", true);
  });
}

async function loadCustomerPage() {
  const [products, auth, pricingResult] = await Promise.all([
    api("/catalog"),
    getSignedInProfile().catch(() => null),
    api("/delivery-fee")
      .then(data => ({ data }))
      .catch(error => ({ error }))
  ]);
  catalog = products.filter(product => product && product.id);
  const fee = pricingResult.data?.deliveryFeePkr;
  if (pricingResult.error
    || typeof fee !== "number"
    || fee !== EXPECTED_DELIVERY_FEE_PKR) {
    deliveryFeePkr = null;
    setStatus("checkout-status", "Delivery pricing is unavailable. Checkout is disabled until the current charge can be confirmed.", true);
  } else {
    deliveryFeePkr = fee;
  }
  const categorySelect = byId("category-filter");
  if (categorySelect) {
    const categories = [...new Map(catalog.map(product => [
      product.category_id,
      product.category_name
    ])).entries()].filter(([id, name]) => id && name);
    categories.forEach(([id, name]) => {
      const option = element("option", "", name);
      option.value = id;
      categorySelect.appendChild(option);
    });
  }
  renderCatalog();
  renderCart();
  if (auth?.profile.role === "customer") {
    setText("customer-greeting", `Hello, ${auth.profile.full_name || "Customer"}`);
    await loadCustomerOrders();
  } else if (deliveryFeePkr !== null) {
    setStatus("checkout-status", "Sign in with a customer account to place an order.");
    const orderList = byId("customer-orders");
    if (orderList) orderList.replaceChildren(element("p", "text-muted", "Sign in to view your orders."));
  }
}

function renderCatalog() {
  const grid = byId("product-grid");
  if (!grid) return;
  const search = (byId("product-search")?.value || "").trim().toLowerCase();
  const category = byId("category-filter")?.value || "all";
  const products = catalog.filter(product =>
    (!search || `${product.name} ${product.description || ""} ${product.sku}`.toLowerCase().includes(search))
    && (category === "all" || product.category_id === category)
  );
  const cards = products.map(product => {
    const card = element("article", "product-card");
    card.dataset.name = product.name;
    card.dataset.category = product.category_id || "";
    const imageBlock = element("button", "product-image product-image-trigger");
    imageBlock.type = "button";
    imageBlock.setAttribute("aria-label", `View ${product.name} details`);
    imageBlock.addEventListener("click", () => openProductDetails(product));
    setProductImage(imageBlock, product);

    const details = element("div", "product-details");
    const description = element("div");
    const title = element("h3");
    const titleButton = element("button", "product-name-trigger", product.name);
    titleButton.type = "button";
    titleButton.addEventListener("click", () => openProductDetails(product));
    title.appendChild(titleButton);
    description.append(title, element("p", "", product.description || product.sku));
    details.append(description, element("strong", "", money(product.unit_price)));
    const availability = productAvailability(product);
    const stockText = element("small", `product-availability ${availability.className}`, availability.label);
    const add = element("button", "add-cart", availability.available ? "Add to Cart" : "Out of Stock");
    add.type = "button";
    add.disabled = !availability.available;
    add.addEventListener("click", () => addToCart(product));
    card.append(imageBlock, details, stockText, add);
    return card;
  });
  grid.replaceChildren(...cards);
  const noProducts = byId("no-products");
  if (noProducts) noProducts.hidden = products.length > 0;
}

function productAvailability(product) {
  if (product.is_available === true) {
    return { available: true, label: "In Stock", className: "in-stock" };
  }
  if (product.is_available === false) {
    return { available: false, label: "Out of Stock", className: "out-of-stock" };
  }
  return { available: false, label: "Availability unavailable", className: "availability-unknown" };
}

function setProductImage(target, product) {
  const fallback = () => {
    target.replaceChildren(element("div", "product-image-placeholder", product.category_name || "Paperly"));
  };
  if (!product.image_url) {
    fallback();
    return;
  }

  const image = element("img");
  image.src = product.image_url;
  image.alt = product.name || product.category_name || "Paperly stationery";
  image.loading = "lazy";
  image.addEventListener("error", fallback, { once: true });
  target.replaceChildren(image);
}

function addProductSpecification(list, label, value) {
  if (value === undefined || value === null || String(value).trim() === "") return;
  const row = element("div", "product-spec-row");
  row.append(element("dt", "", label), element("dd", "", value));
  list.appendChild(row);
}

function descriptionSpecification(description, pattern) {
  const match = String(description || "").match(pattern);
  return match?.[1]?.trim() || null;
}

function renderProductSpecifications(product) {
  const specifications = byId("product-detail-specs");
  if (!specifications) return;
  specifications.replaceChildren();

  addProductSpecification(specifications, "SKU", product.sku);
  addProductSpecification(specifications, "Category", product.category_name);

  const description = product.description || "";
  const size = product.size
    || product.product_size
    || product.dimensions
    || descriptionSpecification(description, /(?:^|[\s,;])(?:size|dimensions?)\s*[:\-]\s*([^.;\n]+)/i)
    || descriptionSpecification(description, /\b((?:A|B)[0-5](?:\s*(?:size|format))?)\b/i);
  const sheets = product.sheet_count
    ?? product.sheets
    ?? descriptionSpecification(description, /\b([\d,]+\s+sheets?)\b/i);
  const pages = product.page_count
    ?? product.pages
    ?? descriptionSpecification(description, /\b([\d,]+\s+pages?)\b/i);

  addProductSpecification(specifications, "Size", size);
  addProductSpecification(specifications, "Sheets", sheets);
  addProductSpecification(specifications, "Pages", pages);
}

function openProductDetails(product) {
  const dialog = byId("product-detail-dialog");
  if (!dialog) return;
  selectedDetailProduct = product;
  setProductImage(byId("product-detail-image"), product);
  setText("product-detail-name", product.name);
  setText("product-detail-category", product.category_name);
  setText("product-detail-description", product.description || "No description available.");
  setText("product-detail-price", money(product.unit_price));
  renderProductSpecifications(product);
  const availability = productAvailability(product);
  const status = byId("product-detail-availability");
  if (status) {
    status.textContent = availability.label;
    status.className = `product-availability ${availability.className}`;
  }
  byId("product-detail-quantity").value = "1";
  byId("product-detail-add").disabled = !availability.available;
  dialog.showModal();
}

function closeProductDetails() {
  const dialog = byId("product-detail-dialog");
  if (dialog?.open) dialog.close();
  selectedDetailProduct = null;
}

function updateDetailQuantity(delta) {
  const input = byId("product-detail-quantity");
  if (!input) return;
  const quantity = Number.parseInt(input.value, 10);
  input.value = String(Math.max(1, (Number.isInteger(quantity) ? quantity : 1) + delta));
}

function addDetailProductToCart() {
  const input = byId("product-detail-quantity");
  if (!selectedDetailProduct || !input?.reportValidity()) return;
  addToCart(selectedDetailProduct, Number(input.value));
  closeProductDetails();
}

function addToCart(product, quantity = 1) {
  if (!Number.isInteger(quantity) || quantity < 1) {
    showMessage("Choose a valid quantity.", true);
    return;
  }
  const item = cart.find(entry => entry.productId === product.id);
  if (item) item.quantity += quantity;
  else cart.push({ productId: product.id, quantity });
  saveCart();
  renderCart();
  showMessage(`${product.name} added to your cart.`);
}

function renderCart() {
  const target = byId("cart-items");
  if (!target) return;
  const count = cart.reduce((sum, item) => sum + item.quantity, 0);
  setText("cart-count", count);
  const subtotal = cart.reduce((sum, item) => {
    const product = catalog.find(entry => entry.id === item.productId);
    return sum + (Number(product?.unit_price) || 0) * item.quantity;
  }, 0);
  const deliveryCharge = cart.length ? deliveryFeePkr : 0;
  const estimatedTotal = deliveryCharge === null ? null : subtotal + deliveryCharge;
  setText("cart-subtotal", money(subtotal));
  setText("delivery-charge", deliveryCharge === null ? "Unavailable" : money(deliveryCharge));
  setText("cart-total", estimatedTotal === null ? "Unavailable" : money(estimatedTotal));
  const checkoutButton = byId("checkout-button");
  if (checkoutButton) checkoutButton.disabled = deliveryFeePkr === null;

  if (!cart.length) {
    target.replaceChildren(element("p", "text-muted mb-0", "Your bag is currently empty."));
    return;
  }
  const rows = cart.map(item => {
    const product = catalog.find(entry => entry.id === item.productId);
    const name = product?.name || "Unavailable product";
    const row = element("div", "cart-item-row");
    const image = element("div", "cart-product-image");
    if (product) setProductImage(image, product);
    else image.appendChild(element("div", "product-image-placeholder", "Paperly"));
    const info = element("div", "cart-item-info");
    info.append(
      element("strong", "", name),
      element("p", "small text-muted mb-0", `${money(product?.unit_price)} each`)
    );
    const lineSubtotal = element("strong", "cart-item-subtotal", money((Number(product?.unit_price) || 0) * item.quantity));
    const controls = element("div", "cart-item-controls");
    const quantityControls = element("div", "cart-quantity-controls");
    const decrement = element("button", "cart-quantity-button", "−");
    decrement.type = "button";
    decrement.setAttribute("aria-label", `Decrease ${name} quantity`);
    decrement.addEventListener("click", () => changeCartQuantity(item.productId, -1));
    const quantity = element("span", "cart-item-quantity", item.quantity);
    const increment = element("button", "cart-quantity-button", "+");
    increment.type = "button";
    increment.setAttribute("aria-label", `Increase ${name} quantity`);
    increment.addEventListener("click", () => changeCartQuantity(item.productId, 1));
    quantityControls.append(decrement, quantity, increment);
    const remove = element("button", "cart-remove-button", "Remove");
    remove.type = "button";
    remove.setAttribute("aria-label", `Remove ${name} from cart`);
    remove.addEventListener("click", () => removeCartItem(item.productId));
    controls.append(quantityControls, remove);
    row.append(image, info, lineSubtotal, controls);
    return row;
  });
  target.replaceChildren(...rows);
}

function changeCartQuantity(productId, delta) {
  const item = cart.find(entry => entry.productId === productId);
  if (!item) return;
  item.quantity += delta;
  if (item.quantity <= 0) cart = cart.filter(entry => entry.productId !== productId);
  saveCart();
  renderCart();
}

function removeCartItem(productId) {
  cart = cart.filter(entry => entry.productId !== productId);
  saveCart();
  renderCart();
}

async function checkout() {
  if (!cart.length) {
    showMessage("Your shopping bag is empty.", true);
    return;
  }
  if (deliveryFeePkr === null) {
    setStatus("checkout-status", "Delivery pricing is unavailable. Checkout cannot continue until the server confirms the delivery charge.", true);
    return;
  }
  const addressLine = byId("shipping-line1")?.value.trim();
  const city = byId("shipping-city")?.value.trim();
  const postalCode = byId("shipping-postal")?.value.trim() || "";
  if (!addressLine) {
    setStatus("checkout-status", "Enter a delivery address to continue.", true);
    return;
  }
  if (!city) {
    setStatus("checkout-status", "Enter a city to continue.", true);
    return;
  }
  if (postalCode && !/^[0-9]{5}$/.test(postalCode)) {
    setStatus("checkout-status", "Postal code must be exactly 5 digits.", true);
    return;
  }
  try {
    const profile = await getSignedInProfile();
    if (!profile || profile.profile.role !== "customer") {
      setStatus("checkout-status", "Sign in with a customer account to continue checkout.", true);
      location.href = "customer-login.html";
      return;
    }
    const requestPayload = {
      items: cart.map(item => ({ productId: item.productId, quantity: item.quantity })),
      shippingAddress: {
        address_line1: addressLine,
        city,
        postal_code: postalCode || null
      }
    };
    const signature = JSON.stringify(requestPayload);
    if (signature !== pendingCheckoutSignature) {
      pendingCheckoutSignature = signature;
      pendingCheckoutRequestKey = crypto.randomUUID();
    }
    const order = await api("/customer/orders", {
      method: "POST",
      body: {
        requestKey: pendingCheckoutRequestKey,
        ...requestPayload
      }
    });
    pendingCheckoutRequestKey = null;
    pendingCheckoutSignature = null;
    cart = [];
    saveCart();
    renderCart();
    setStatus("checkout-status", `Order ${order.id} placed. Your order history is being refreshed.`);
    await loadCustomerOrders();
    location.hash = "orders";
  } catch (error) {
    setStatus("checkout-status", error.message, true);
  }
}

function isCustomerOrderTrackingActive(userId, session) {
  return orderTrackingActive
    && orderTrackingUserId === userId
    && orderTrackingSession === session
    && customerAuthUserId === userId
    && currentUser?.id === userId;
}

function initCustomerOrderAuthTracking() {
  if (customerAuthStateSubscriptionPromise) return customerAuthStateSubscriptionPromise;
  customerAuthStateSubscriptionPromise = getClient()
    .then(supabase => {
      const { data } = supabase.auth.onAuthStateChange(handleCustomerAuthStateChange);
      return data.subscription;
    })
    .catch(error => {
      customerAuthStateSubscriptionPromise = null;
      console.error("Could not monitor the customer authentication session.", error);
    });
  return customerAuthStateSubscriptionPromise;
}

function invalidateCustomerOrderRequests() {
  customerOrdersRequestSequence += 1;
}

function handleCustomerAuthStateChange(_event, session) {
  const userId = session?.user?.id;
  if (!userId) {
    customerAuthGeneration += 1;
    invalidateCustomerOrderRequests();
    customerAuthUserId = null;
    customerProfileSyncGeneration = customerAuthGeneration;
    currentUser = null;
    currentProfile = null;
    stopCustomerOrderTracking();
    byId("customer-orders")?.replaceChildren();
    return;
  }

  if (customerAuthUserId !== userId) {
    customerAuthGeneration += 1;
    invalidateCustomerOrderRequests();
    customerAuthUserId = userId;
    customerProfileSyncGeneration = -1;
    currentUser = null;
    currentProfile = null;
    stopCustomerOrderTracking();
    byId("customer-orders")?.replaceChildren();
  }

  if (currentUser?.id === userId && currentProfile) {
    if (currentProfile.role === "customer" && !orderTrackingActive) {
      loadCustomerOrders().catch(error => {
        console.error("Could not restart customer order tracking.", error);
      });
    }
    return;
  }

  if (customerProfileSyncGeneration === customerAuthGeneration) return;
  const generation = customerAuthGeneration;
  customerProfileSyncGeneration = generation;
  Promise.resolve().then(async () => {
    const result = await api("/auth/me");
    if (generation !== customerAuthGeneration
      || customerAuthUserId !== userId
      || result.user?.id !== userId) return;
    currentUser = result.user;
    currentProfile = result.profile;
    if (currentProfile?.role === "customer") {
      setText("customer-greeting", `Hello, ${currentProfile.full_name || "Customer"}`);
      await loadCustomerOrders();
    }
  }).catch(error => {
    if (generation === customerAuthGeneration) {
      customerProfileSyncGeneration = -1;
    }
    console.error("Could not sync customer order tracking with the current session.", error);
  });
}

function ensureCustomerOrderPolling(userId, session) {
  if (orderTrackingTimer || !isCustomerOrderTrackingActive(userId, session)) return;
  orderTrackingTimer = window.setInterval(() => {
    if (isCustomerOrderTrackingActive(userId, session)
      && document.visibilityState === "visible") {
      loadCustomerOrders(false).catch(() => reportCustomerOrderRefreshError());
    }
  }, 30000);
}

function reportCustomerOrderRefreshError() {
  if (customerOrderRefreshErrorReported) return;
  customerOrderRefreshErrorReported = true;
  console.error("Could not refresh customer orders; automatic retries remain active.");
}

function stopCustomerOrderTracking() {
  orderTrackingActive = false;
  orderTrackingSession += 1;
  orderTrackingUserId = null;

  if (orderTrackingChannel) {
    const channel = orderTrackingChannel;
    orderTrackingChannel = null;
    getClient()
      .then(supabase => supabase.removeChannel(channel))
      .then(status => {
        if (status !== "ok") {
          console.warn("Customer order tracking channel cleanup was incomplete.", status);
        }
      })
      .catch(error => console.error("Customer order tracking channel cleanup failed.", error));
  }
  if (orderTrackingTimer) {
    window.clearInterval(orderTrackingTimer);
    orderTrackingTimer = null;
  }
}

async function startCustomerOrderTracking() {
  if (!currentUser?.id
    || currentUser.id !== customerAuthUserId
    || currentProfile?.role !== "customer") return;
  if (orderTrackingActive && orderTrackingUserId === currentUser.id) return;
  stopCustomerOrderTracking();
  const userId = currentUser.id;
  const session = orderTrackingSession;
  orderTrackingUserId = userId;
  orderTrackingActive = true;
  ensureCustomerOrderPolling(userId, session);

  try {
    const supabase = await getClient();
    if (!isCustomerOrderTrackingActive(userId, session)) return;
    if (typeof supabase.channel !== "function") return;
    const channel = supabase
      .channel(`customer-orders-${userId}`)
      .on("postgres_changes", {
        event: "*",
        schema: "public",
        table: "orders",
        filter: `customer_id=eq.${userId}`
      }, () => {
        if (isCustomerOrderTrackingActive(userId, session)) {
          loadCustomerOrders(false).catch(() => reportCustomerOrderRefreshError());
        }
      })
      .subscribe(status => {
        if (!isCustomerOrderTrackingActive(userId, session)) return;
        if (status === "SUBSCRIBED") {
          if (orderTrackingTimer) {
            window.clearInterval(orderTrackingTimer);
            orderTrackingTimer = null;
          }
        } else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT" || status === "CLOSED") {
          ensureCustomerOrderPolling(userId, session);
        }
      });
    if (!isCustomerOrderTrackingActive(userId, session)) {
      await supabase.removeChannel(channel);
      return;
    }
    orderTrackingChannel = channel;
  } catch {
    ensureCustomerOrderPolling(userId, session);
  }
}

function handleCustomerPageShow(event) {
  if (!event.persisted || !currentUser?.id) return;
  return loadCustomerOrders().catch(error => {
    console.error("Could not restart customer order tracking after page restore.", error);
  });
}

async function loadCustomerOrders(startTracking = true) {
  const target = byId("customer-orders");
  if (!target) return;
  const requestSequence = ++customerOrdersRequestSequence;
  const authGeneration = customerAuthGeneration;
  const authUserId = customerAuthUserId;
  const orders = await api("/customer/orders");
  if (requestSequence !== customerOrdersRequestSequence
    || authGeneration !== customerAuthGeneration
    || authUserId !== customerAuthUserId) return;
  customerOrderRefreshErrorReported = false;
  const list = element("div", "d-grid gap-3");
  orders.forEach(order => {
    const card = element("article", "panel p-4");
    const heading = element("div", "d-flex justify-content-between align-items-start gap-3");
    const title = element("div");
    title.append(element("h3", "h5", order.order_number), element("small", "text-muted", new Date(order.created_at).toLocaleString()));
    heading.append(title, statusPill(order.status));
    const lines = element("ul", "mt-3 mb-2");
    (order.order_items || []).forEach(item => {
      lines.appendChild(element("li", "", `${item.product_name_snapshot} × ${item.quantity} — ${money(item.unit_price * item.quantity)}`));
    });
    const totals = element("dl", "order-total-breakdown");
    addProductSpecification(totals, "Subtotal", money(order.subtotal));
    addProductSpecification(totals, "Delivery", money(order.delivery_fee));
    addProductSpecification(totals, "Order total", money(order.total));
    card.append(heading, lines, totals);
    const history = element("p", "small text-muted mb-0 mt-2",
      (order.order_history || []).map(event => `${event.new_status}: ${new Date(event.created_at).toLocaleDateString()}`).join(" · "));
    if (history.textContent) card.appendChild(history);
    list.appendChild(card);
  });
  target.replaceChildren(...(orders.length ? [list] : [element("p", "text-muted", "No orders yet.")]));
  if (startTracking) {
    await startCustomerOrderTracking();
  }
}

async function initEmployee() {
  const workspace = await requireWorkspaceRole("employee");
  if (!workspace) return;
  const profile = await api("/employee/profile");
  const name = profile.profiles?.full_name || workspace.profile.full_name || "Employee";
  setText("employee-welcome", `Welcome back, ${name}.`);
  setText("employee-sidebar-name", name);
  setText("employee-profile-name", name);
  setText("employee-profile-department", profile.department || profile.job_title || "Production");
  setText("employee-avatar", initials(name));
  setText("employee-avatar-small", initials(name));
  setText("employee-status", profile.is_active ? "Account active" : "Account inactive");
  const [tasks, notifications] = await Promise.all([
    api("/employee/tasks"),
    api("/notifications")
  ]);
  renderEmployeeTasks(tasks);
  const unread = notifications.filter(notification => !notification.read_at);
  document.querySelectorAll(".icon-btn").forEach(button => {
    button.addEventListener("click", () => showMessage(
      unread.length ? unread.map(item => item.title).slice(0, 3).join(" · ") : "No new notifications."
    ));
  });
}

function renderEmployeeTasks(tasks) {
  const list = byId("employee-task-list");
  const orderRows = byId("employee-orders");
  const active = tasks.filter(task => ["assigned", "in_progress"].includes(task.task_status));
  const completed = tasks.filter(task => task.task_status === "completed");
  const materialsCount = new Set(tasks.map(task => task.order_item_id)).size;
  setText("employee-task-count", tasks.length);
  setText("employee-active-count", active.length);
  setText("employee-completed-count", completed.length);
  setText("employee-material-count", materialsCount);
  setText("employee-order-count", `${new Set(active.map(task => task.order_id)).size} active orders`);
  if (!list || !orderRows) return;
  if (!tasks.length) {
    list.replaceChildren(element("p", "text-muted", "No production tasks are currently assigned to you."));
    const empty = element("tr");
    const cell = element("td", "text-muted", "No assigned orders.");
    cell.colSpan = 6;
    empty.appendChild(cell);
    orderRows.replaceChildren(empty);
    return;
  }
  list.replaceChildren(...tasks.map((task, index) => renderEmployeeTask(task, index)));
  const rows = tasks.map(task => {
    const tr = element("tr");
    [
      task.orders?.order_number || "—",
      task.order_items?.product_name_snapshot || task.products?.name || "—",
      `${task.quantity} units`,
      task.due_date || "—",
      task.priority || "normal"
    ].forEach(value => tr.appendChild(element("td", "", value)));
    const status = element("td");
    status.appendChild(statusPill(task.task_status));
    tr.appendChild(status);
    return tr;
  });
  orderRows.replaceChildren(...rows);
}

function renderEmployeeTask(task, index) {
  const card = element("article", "production-item");
  const icon = element("div", "prod-icon", String(index + 1).padStart(2, "0"));
  const info = element("div", "prod-info");
  const title = element("strong", "", `${task.products?.name || task.order_items?.product_name_snapshot || "Production task"} — ${task.orders?.order_number || ""}`);
  const details = element("small", "", `${task.quantity_completed || 0} / ${task.quantity} completed · Due ${task.due_date || "—"}`);
  info.append(title, details);
  const status = statusPill(task.task_status);
  card.append(icon, info, status);

  const controls = element("details", "mt-2 mb-3");
  controls.appendChild(element("summary", "text-link", "Task details, materials and updates"));
  const body = element("div", "mt-3");
  const historyButton = element("button", "btn btn-sm btn-outline-secondary me-2", "Task history");
  historyButton.type = "button";
  historyButton.addEventListener("click", () => loadTaskHistory(task.id, body));
  body.appendChild(historyButton);
  if (["assigned", "in_progress"].includes(task.task_status)) {
    body.appendChild(renderTaskProgressForm(task));
    body.appendChild(renderMaterialUsageForm(task));
  }
  const materialList = element("div", "small text-muted mt-2", "Loading reserved materials…");
  body.appendChild(materialList);
  controls.appendChild(body);
  card.appendChild(controls);
  api(`/employee/tasks/${task.id}/materials`)
    .then(allocations => renderTaskMaterials(materialList, allocations))
    .catch(error => materialList.textContent = error.message);
  return card;
}

function renderTaskProgressForm(task) {
  const form = element("form", "row g-2 mt-3");
  const quantityWrap = element("div", "col-sm-3");
  quantityWrap.appendChild(element("label", "form-label", "Completed quantity"));
  const quantity = element("input", "form-control");
  quantity.type = "number";
  quantity.min = String(task.quantity_completed || 0);
  quantity.max = String(task.quantity);
  quantity.value = String(task.quantity_completed || 0);
  quantity.required = true;
  quantityWrap.appendChild(quantity);
  const statusWrap = element("div", "col-sm-3");
  statusWrap.appendChild(element("label", "form-label", "Task status"));
  const status = element("select", "form-select");
  [["in_progress", "In progress"], ["completed", "Completed"]].forEach(([value, label]) => {
    const option = element("option", "", label);
    option.value = value;
    status.appendChild(option);
  });
  statusWrap.appendChild(status);
  status.addEventListener("change", () => {
    if (status.value === "completed") quantity.value = String(task.quantity);
  });
  const noteWrap = element("div", "col-sm-4");
  noteWrap.appendChild(element("label", "form-label", "Note (optional)"));
  const note = element("input", "form-control");
  note.maxLength = 1000;
  noteWrap.appendChild(note);
  const submitWrap = element("div", "col-sm-2 d-flex align-items-end");
  const submit = element("button", "btn btn-sm btn-dark w-100", "Save");
  submit.type = "submit";
  submitWrap.appendChild(submit);
  form.append(quantityWrap, statusWrap, noteWrap, submitWrap);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    try {
      await api(`/employee/tasks/${task.id}/progress`, {
        method: "POST",
        body: { quantityCompleted: Number(quantity.value), status: status.value, note: note.value }
      });
      showMessage("Task progress updated.");
      const updatedTasks = await api("/employee/tasks");
      renderEmployeeTasks(updatedTasks);
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  return form;
}

function renderMaterialUsageForm(task) {
  const form = element("form", "row g-2 mt-3");
  const typeWrap = element("div", "col-sm-2");
  typeWrap.appendChild(element("label", "form-label", "Record"));
  const type = element("select", "form-select");
  [["consumption", "Used"], ["wastage", "Wastage"]].forEach(([value, label]) => {
    const option = element("option", "", label);
    option.value = value;
    type.appendChild(option);
  });
  typeWrap.appendChild(type);
  const materialWrap = element("div", "col-sm-4");
  materialWrap.appendChild(element("label", "form-label", "Reserved material"));
  const material = element("select", "form-select");
  material.required = true;
  const placeholder = element("option", "", "Select material");
  placeholder.value = "";
  material.appendChild(placeholder);
  materialWrap.appendChild(material);
  const quantityWrap = element("div", "col-sm-2");
  quantityWrap.appendChild(element("label", "form-label", "Quantity"));
  const quantity = element("input", "form-control");
  quantity.type = "number";
  quantity.min = "0.0001";
  quantity.step = "0.0001";
  quantity.required = true;
  quantityWrap.appendChild(quantity);
  const reasonWrap = element("div", "col-sm-2");
  reasonWrap.appendChild(element("label", "form-label", "Wastage reason"));
  const reason = element("select", "form-select");
  [["defect", "Defect"], ["setup", "Setup"], ["handling", "Handling"], ["damage", "Damage"], ["other", "Other"]]
    .forEach(([value, label]) => {
      const option = element("option", "", label);
      option.value = value;
      reason.appendChild(option);
    });
  reasonWrap.appendChild(reason);
  const submitWrap = element("div", "col-sm-2 d-flex align-items-end");
  const submit = element("button", "btn btn-sm btn-outline-dark w-100", "Record");
  submit.type = "submit";
  submitWrap.appendChild(submit);
  form.append(typeWrap, materialWrap, quantityWrap, reasonWrap, submitWrap);
  type.addEventListener("change", () => { reasonWrap.hidden = type.value !== "wastage"; });
  reasonWrap.hidden = true;
  api(`/employee/tasks/${task.id}/materials`)
    .then(allocations => allocations.forEach(allocation => {
      const option = element("option", "", `${allocation.raw_materials?.name || allocation.raw_material_id} (${allocation.required_quantity} ${allocation.raw_materials?.unit_of_measure || ""} reserved)`);
      option.value = allocation.raw_material_id;
      material.appendChild(option);
    }))
    .catch(error => showMessage(error.message, true));
  form.addEventListener("submit", async event => {
    event.preventDefault();
    form.dataset.idempotencyKey ||= crypto.randomUUID();
    submit.disabled = true;
    try {
      await api(`/employee/tasks/${task.id}/material-usage`, {
        method: "POST",
        body: {
          rawMaterialId: material.value,
          quantity: Number(quantity.value),
          type: type.value,
          reasonCode: type.value === "wastage" ? reason.value : null,
          idempotencyKey: form.dataset.idempotencyKey
        }
      });
      delete form.dataset.idempotencyKey;
      showMessage(type.value === "wastage" ? "Wastage recorded." : "Material consumption recorded.");
      const tasks = await api("/employee/tasks");
      renderEmployeeTasks(tasks);
    } catch (error) {
      submit.disabled = false;
      showMessage(error.message, true);
    }
  });
  return form;
}

function renderTaskMaterials(target, allocations) {
  target.replaceChildren(element("strong", "", "Reserved materials"));
  if (!allocations.length) {
    target.appendChild(element("p", "mb-0", "No materials are reserved for this task."));
    return;
  }
  const list = element("ul", "mb-0");
  allocations.forEach(item => {
    list.appendChild(element("li", "", `${item.raw_materials?.name || "Material"}: ${item.required_quantity} required, ${item.consumed_quantity} used, ${item.wasted_quantity} wasted, ${item.released_quantity} released`));
  });
  target.appendChild(list);
}

async function loadTaskHistory(taskId, target) {
  try {
    const events = await api(`/employee/tasks/${taskId}/history`);
    const list = element("ul", "small mt-2");
    events.forEach(event => list.appendChild(element("li", "", `${event.event_type.replaceAll("_", " ")} · ${new Date(event.created_at).toLocaleString()}${event.note ? ` · ${event.note}` : ""}`)));
    target.appendChild(list);
  } catch (error) {
    showMessage(error.message, true);
  }
}

async function initAdmin() {
  const workspace = await requireWorkspaceRole("admin");
  if (!workspace) return;
  const name = workspace.profile.full_name || "Administrator";
  setText("admin-profile-name", name);
  setText("admin-avatar", initials(name));
  setText("admin-welcome", `Factory overview, ${name}`);
  setText("admin-avatar", initials(name));
  const recentOrders = await api("/admin/orders");
  const overview = await api("/admin/overview");
  overview.orderCount = recentOrders.filter(order =>
    !["delivered", "cancelled"].includes(order.status)
  ).length;
  overview.deliveredOrders = recentOrders.filter(order => order.status === "delivered").length;
  overview.monthlyRevenue = revenueSeries(recentOrders);
  renderAdminOverview(overview);
  renderRecentOrders(recentOrders.slice(0, 8));
  document.querySelectorAll("[data-admin-resource]").forEach(link => {
    link.addEventListener("click", event => {
      event.preventDefault();
      loadAdminResource(link.dataset.adminResource).catch(error => setAdminError(error));
    });
  });
  byId("admin-export-button")?.addEventListener("click", downloadCurrentCsv);
  byId("admin-add-button")?.addEventListener("click", () => showAdminCreateForm(activeAdminResource));
  const viewAll = document.querySelector(".table-panel .panel-head a");
  viewAll?.addEventListener("click", event => {
    event.preventDefault();
    loadAdminResource("orders").catch(error => setAdminError(error));
  });
  document.querySelectorAll(".icon-btn").forEach(button => {
    button.addEventListener("click", () => loadNotifications());
  });
}

function revenueSeries(orders) {
  const months = [];
  const now = new Date();
  for (let offset = 6; offset >= 0; offset -= 1) {
    const start = new Date(now.getFullYear(), now.getMonth() - offset, 1);
    months.push({
      key: `${start.getFullYear()}-${start.getMonth()}`,
      month: start.toLocaleDateString(undefined, { month: "short" }),
      revenue: 0
    });
  }
  const byKey = new Map(months.map(month => [month.key, month]));
  orders.filter(order => order.status === "delivered").forEach(order => {
    const date = new Date(order.updated_at || order.created_at);
    const item = byKey.get(`${date.getFullYear()}-${date.getMonth()}`);
    if (item) item.revenue += Number(order.total) || 0;
  });
  return months;
}

function renderAdminOverview(data) {
  setText("admin-profile-name", currentProfile?.full_name || "Administrator");
  const kpis = ["revenuePkr", "orderCount", "activeProductCount", "lowStockMaterials", "customerCount"];
  kpis.forEach(key => {
    const node = document.querySelector(`[data-kpi="${key}"]`);
    if (node) node.textContent = key === "revenuePkr" ? money(data[key]) : String(data[key] ?? "0");
  });
  ["pending", "processing", "ready", "delivered"].forEach(status => {
    const node = document.querySelector(`[data-order-count="${status}"]`);
    if (node) node.textContent = String(data[`${status}Orders`] ?? (status === "delivered" ? data.deliveredOrders : 0));
  });
  const chart = byId("revenue-chart");
  if (!chart) return;
  const series = Array.isArray(data.monthlyRevenue) ? data.monthlyRevenue : [];
  if (!series.length) {
    chart.replaceChildren(element("p", "text-muted", "Revenue history will appear when delivered orders are recorded."));
    return;
  }
  const maximum = Math.max(1, ...series.map(point => Number(point.revenue) || 0));
  const bars = element("div", "d-flex align-items-end justify-content-around gap-2 h-100");
  series.forEach(point => {
    const group = element("div", "d-flex flex-column align-items-center justify-content-end h-100 flex-fill");
    const bar = element("div", "revenue-bar");
    bar.style.height = `${Math.max(3, (Number(point.revenue) / maximum) * 100)}%`;
    bar.title = money(point.revenue);
    group.append(bar, element("small", "text-muted mt-2", point.month));
    bars.appendChild(group);
  });
  chart.replaceChildren(bars);
}

function renderRecentOrders(orders) {
  const body = byId("admin-recent-orders");
  if (!body) return;
  const rows = orders.map(order => {
    const firstItem = order.order_items?.[0];
    const tr = element("tr");
    [
      order.order_number,
      relationText(order.profiles) || "Customer",
      firstItem?.product_name_snapshot || `${order.order_items?.length || 0} items`,
      new Date(order.created_at).toLocaleDateString(),
      money(order.total)
    ].forEach(value => tr.appendChild(element("td", "", value)));
    const status = element("td");
    status.appendChild(statusPill(order.status));
    tr.appendChild(status);
    return tr;
  });
  if (!rows.length) {
    const tr = element("tr");
    const td = element("td", "text-muted", "No customer orders yet.");
    td.colSpan = 6;
    tr.appendChild(td);
    body.replaceChildren(tr);
  } else body.replaceChildren(...rows);
}

function setAdminError(error) {
  const target = byId("admin-data");
  if (target) target.hidden = false;
  setStatus("admin-data-status", error.message, true);
}

const reportTypes = [
  ["orders", "Orders"], ["sales", "Sales"], ["purchases", "Purchases"],
  ["consumption", "Material consumption"], ["wastage", "Wastage"],
  ["production", "Production"], ["stock", "Stock valuation"]
];

async function loadAdminResource(resource) {
  activeAdminResource = resource;
  const section = byId("admin-data");
  const content = byId("admin-data-content");
  const addButton = byId("admin-add-button");
  const exportButton = byId("admin-export-button");
  if (!section || !content) return;
  section.hidden = false;
  content.replaceChildren(element("p", "text-muted", "Loading…"));
  setText("admin-data-title", resourceLabel(resource));
  setStatus("admin-data-status", "Loading live records…");
  const creatable = ["categories", "products", "raw-materials", "bom", "suppliers", "employees", "purchase-orders"].includes(resource);
  if (addButton) {
    addButton.hidden = !creatable;
    addButton.textContent = resource === "employees" ? "Invite employee" : resource === "purchase-orders" ? "Create purchase order" : "Add record";
  }
  if (exportButton) exportButton.hidden = !reportTypes.some(([type]) => type === resource);

  if (resource === "reports") {
    renderReports(content);
    setStatus("admin-data-status", "Choose a report to view or export.");
    return;
  }
  if (resource === "orders") {
    const orders = await api("/admin/orders");
    const employees = await api("/admin/employees");
    content.replaceChildren(renderAdminOrders(orders, employees.filter(item => item.is_active)));
    setStatus("admin-data-status", `${orders.length} orders`);
    return;
  }
  if (resource === "purchase-orders") {
    const [orders, materials] = await Promise.all([
      api("/admin/purchase-orders"),
      api("/admin/raw-materials")
    ]);
    content.replaceChildren(renderPurchaseOrders(orders, materials));
    setStatus("admin-data-status", `${orders.length} purchase orders`);
    return;
  }
  if (resource === "goods-receipts") {
    const [receipts, purchaseOrders] = await Promise.all([
      api("/admin/goods-receipts"),
      api("/admin/purchase-orders")
    ]);
    content.replaceChildren(renderGoodsReceipts(receipts, purchaseOrders.filter(item => ["submitted", "partially_received"].includes(item.status))));
    setStatus("admin-data-status", `${receipts.length} goods receipts`);
    return;
  }
  if (resource === "employees") {
    const rows = await api("/admin/employees");
    content.replaceChildren(renderAdminEmployees(rows));
    setStatus("admin-data-status", `${rows.length} employees`);
    return;
  }
  if (resource === "inventory") {
    const balances = await api("/admin/inventory");
    content.replaceChildren(renderInventoryBalances(balances));
    setStatus("admin-data-status", `${balances.length} inventory balances`);
    return;
  }
  const rows = await api(`/admin/${encodeURIComponent(resource)}`);
  content.replaceChildren(renderGenericAdminRows(resource, rows));
  setStatus("admin-data-status", `${rows.length} records`);
}

function renderInventoryBalances(balances) {
  return makeTable(["Item", "On hand", "Reserved", "Available", "Average cost", "Stock value", "Actions"], balances, balance => {
    const tr = element("tr");
    const label = balance.products
      ? `${balance.products.name} (${balance.products.sku})`
      : `${balance.raw_materials?.name || "Raw material"} (${balance.raw_materials?.sku || ""} ${balance.raw_materials?.unit_of_measure || ""})`;
    [
      label,
      balance.quantity_on_hand,
      balance.quantity_reserved,
      Number(balance.quantity_on_hand) - Number(balance.quantity_reserved),
      money(balance.average_unit_cost),
      money(balance.inventory_value)
    ].forEach(value => tr.appendChild(element("td", "", value)));
    const actions = element("td");
    actions.appendChild(actionButton("Adjust stock", () => showInventoryAdjustmentForm(balance, label)));
    tr.appendChild(actions);
    return tr;
  });
}

function showInventoryAdjustmentForm(balance, label) {
  const form = element("form", "panel p-3 mb-3");
  form.appendChild(element("h4", "h6", `Adjust ${label}`));
  const deltaWrap = element("div", "mb-2");
  deltaWrap.appendChild(element("label", "form-label", "Quantity change (+ adds stock, − removes unreserved stock)"));
  const delta = element("input", "form-control");
  delta.type = "number"; delta.step = "0.0001"; delta.required = true;
  deltaWrap.appendChild(delta);
  const costWrap = element("div", "mb-2");
  costWrap.appendChild(element("label", "form-label", "Unit cost for stock increase (PKR)"));
  const cost = element("input", "form-control");
  cost.type = "number"; cost.min = "0"; cost.step = "0.000001";
  costWrap.appendChild(cost);
  const noteWrap = element("div", "mb-2");
  noteWrap.appendChild(element("label", "form-label", "Adjustment reason"));
  const note = element("input", "form-control");
  note.maxLength = 1000; note.required = true;
  noteWrap.appendChild(note);
  const submit = element("button", "btn-dark me-2", "Post adjustment");
  submit.type = "submit";
  const close = element("button", "btn btn-outline-secondary", "Close");
  close.type = "button"; close.addEventListener("click", () => form.remove());
  form.append(deltaWrap, costWrap, noteWrap, submit, close);
  delta.addEventListener("input", () => { costWrap.hidden = Number(delta.value) <= 0; });
  costWrap.hidden = true;
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const quantityDelta = Number(delta.value);
    const unitCost = quantityDelta > 0 ? Number(cost.value) : null;
    if (!Number.isFinite(quantityDelta) || quantityDelta === 0
      || (quantityDelta > 0 && (!Number.isFinite(unitCost) || unitCost < 0))
      || !note.value.trim()) {
      showMessage("Enter a non-zero quantity, valid cost for increases, and a reason.", true);
      return;
    }
    form.dataset.requestKey ||= crypto.randomUUID();
    try {
      await api("/admin/inventory/adjustments", {
        method: "POST",
        body: {
          inventoryBalanceId: balance.id,
          quantityDelta,
          unitCost,
          idempotencyKey: form.dataset.requestKey,
          note: note.value.trim()
        }
      });
      delete form.dataset.requestKey;
      showMessage("Inventory adjustment posted with an audit transaction.");
      await loadAdminResource("inventory");
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  byId("admin-data-content").prepend(form);
}

function resourceLabel(resource) {
  const labels = {
    "raw-materials": "Raw materials", bom: "Product recipes",
    "production-tasks": "Production tasks", "purchase-orders": "Purchase orders",
    "goods-receipts": "Goods receipts"
  };
  return labels[resource] || resource.charAt(0).toUpperCase() + resource.slice(1);
}

function renderReports(container) {
  const controls = element("div", "d-flex flex-wrap gap-2 mb-3");
  const select = element("select", "form-select");
  select.style.maxWidth = "280px";
  reportTypes.forEach(([value, label]) => {
    const option = element("option", "", label);
    option.value = value;
    select.appendChild(option);
  });
  const run = element("button", "btn-dark", "Run report");
  run.type = "button";
  const output = element("div", "table-responsive");
  run.addEventListener("click", async () => {
    try {
      const result = await api(`/admin/reports?type=${encodeURIComponent(select.value)}`);
      output.replaceChildren(makeTable(
        result.rows.length ? Object.keys(result.rows[0]) : ["Report"],
        result.rows,
        row => {
          const tr = element("tr");
          Object.keys(result.rows[0] || {}).forEach(key => tr.appendChild(element("td", "", relationText(row[key]))));
          if (!result.rows.length) tr.appendChild(element("td", "text-muted", "No report data."));
          return tr;
        }
      ));
      activeAdminResource = select.value;
      byId("admin-export-button").hidden = false;
      setStatus("admin-data-status", `${result.rows.length} ${select.value} report rows`);
    } catch (error) {
      setAdminError(error);
    }
  });
  controls.append(select, run);
  container.replaceChildren(controls, output);
}

function renderAdminOrders(orders, employees) {
  return makeTable(["Order", "Customer", "Items", "Total", "Status", "Actions"], orders, order => {
    const tr = element("tr");
    const items = (order.order_items || []).map(item => `${item.product_name_snapshot} × ${item.quantity}`).join("; ");
    [order.order_number, relationText(order.profiles), items, money(order.total)].forEach(value => tr.appendChild(element("td", "", value)));
    const status = element("td");
    status.appendChild(statusPill(order.status));
    tr.appendChild(status);
    const actions = element("td");
    if (order.status === "pending" && employees.length) {
      actions.appendChild(actionButton("Assign & process", () => renderProcessForm(order, employees)));
    } else if (order.status === "pending") {
      actions.appendChild(element("small", "text-muted", "No active employees"));
    }
    if (["pending", "processing", "ready"].includes(order.status)) actions.appendChild(actionButton("Cancel", () => transitionOrder(order, "cancel")));
    if (order.status === "ready") actions.appendChild(actionButton("Dispatch", () => transitionOrder(order, "dispatch")));
    if (order.status === "dispatched") actions.appendChild(actionButton("Mark delivered", () => transitionOrder(order, "deliver")));
    tr.appendChild(actions);
    return tr;
  });
}

function actionButton(label, action) {
  const button = element("button", "btn btn-sm btn-outline-dark me-1 mb-1", label);
  button.type = "button";
  button.addEventListener("click", action);
  return button;
}

function renderProcessForm(order, employees) {
  const content = byId("admin-data-content");
  const form = element("form", "panel p-3 mb-3");
  form.appendChild(element("h4", "h6", `Assign tasks for ${order.order_number}`));
  (order.order_items || []).forEach(item => {
    const row = element("div", "row g-2 align-items-end mb-2");
    const itemLabel = element("div", "col-md-4", `${item.product_name_snapshot} × ${item.quantity}`);
    const employeeWrap = element("div", "col-md-4");
    employeeWrap.appendChild(element("label", "form-label", "Employee"));
    const select = element("select", "form-select");
    select.required = true;
    select.dataset.orderItemId = item.id;
    employees.forEach(employee => {
      const option = element("option", "", `${employee.profiles?.full_name || employee.employee_number} · ${employee.employee_number}`);
      option.value = employee.id;
      select.appendChild(option);
    });
    if (!employees.length) select.appendChild(element("option", "", "No active employees"));
    employeeWrap.appendChild(select);
    const dueWrap = element("div", "col-md-4");
    dueWrap.appendChild(element("label", "form-label", "Due date"));
    const dueDate = element("input", "form-control");
    dueDate.type = "date";
    dueDate.required = true;
    dueDate.value = new Date(Date.now() + 7 * 86400000).toISOString().slice(0, 10);
    dueDate.dataset.dueDateFor = item.id;
    dueWrap.appendChild(dueDate);
    row.append(itemLabel, employeeWrap, dueWrap);
    form.appendChild(row);
  });
  const submit = element("button", "btn-dark me-2", employees.length ? "Start processing" : "No active employees");
  submit.type = "submit";
  submit.disabled = employees.length === 0;
  const cancel = element("button", "btn btn-outline-secondary", "Close");
  cancel.type = "button";
  cancel.addEventListener("click", () => form.remove());
  form.append(submit, cancel);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const assignments = [...form.querySelectorAll("[data-order-item-id]")].map(select => ({
      orderItemId: select.dataset.orderItemId,
      employeeId: select.value,
      dueDate: form.querySelector(`[data-due-date-for="${select.dataset.orderItemId}"]`).value
    }));
    try {
      await api(`/admin/orders/${order.id}/process`, { method: "POST", body: { assignments } });
      showMessage("Order entered processing and material reservations were recorded.");
      await loadAdminResource("orders");
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  content.prepend(form);
}

async function transitionOrder(order, action) {
  if (!confirm(`${action === "cancel" ? "Cancel" : `Mark ${order.order_number} as ${action}`}?`)) return;
  const note = action === "cancel" ? prompt("Cancellation note (optional):") : null;
  try {
    await api(`/admin/orders/${order.id}/${action}`, {
      method: "POST",
      body: action === "cancel" ? { note } : {}
    });
    showMessage(`Order ${action} completed.`);
    await loadAdminResource("orders");
  } catch (error) {
    showMessage(error.message, true);
  }
}

function renderAdminEmployees(rows) {
  return makeTable(["Employee", "Number", "Department", "Title", "Status", "Actions"], rows, employee => {
    const tr = element("tr");
    [
      relationText(employee.profiles),
      employee.employee_number,
      employee.department,
      employee.job_title,
      employee.is_active ? "Active" : "Inactive"
    ].forEach(value => tr.appendChild(element("td", "", value)));
    const actions = element("td");
    actions.appendChild(actionButton(employee.is_active ? "Deactivate" : "Activate", async () => {
      try {
        await api(`/admin/employees/${employee.id}`, {
          method: "PATCH",
          body: { is_active: !employee.is_active }
        });
        await loadAdminResource("employees");
      } catch (error) {
        showMessage(error.message, true);
      }
    }));
    tr.appendChild(actions);
    return tr;
  });
}

function renderGenericAdminRows(resource, rows) {
  const displayFields = {
    customers: ["full_name", "phone", "created_at", "disabled_at"],
    categories: ["name", "slug", "description", "is_active"],
    products: ["sku", "name", "categories", "unit_price", "inventory_balances"],
    inventory: ["products", "raw_materials", "quantity_on_hand", "quantity_reserved", "average_unit_cost", "inventory_value"],
    "raw-materials": ["sku", "name", "unit_of_measure", "reorder_level", "inventory_balances", "is_active"],
    bom: ["products", "raw_materials", "quantity_required"],
    "production-tasks": ["orders", "order_items", "employees", "quantity", "quantity_completed", "task_status", "due_date", "priority"],
    suppliers: ["supplier_code", "name", "email", "phone", "is_active"]
  };
  const fields = displayFields[resource] || (rows.length ? Object.keys(rows[0]) : []);
  const headers = [...fields.map(field => field.replaceAll("_", " ")), ...(resource in editFields ? ["Actions"] : [])];
  return makeTable(headers.length ? headers : ["Records"], rows, row => {
    const tr = element("tr");
    fields.forEach(field => {
      let value = row[field];
      if (field === "unit_price" || field === "average_unit_cost" || field === "inventory_value") value = money(value);
      else if (field === "inventory_balances" && Array.isArray(value)) {
        value = value.map(balance => `${balance.quantity_on_hand} on hand / ${balance.quantity_reserved} reserved${balance.inventory_value != null ? ` · ${money(balance.inventory_value)}` : ""}`).join("; ");
      } else value = relationText(value);
      tr.appendChild(element("td", "", value));
    });
    if (resource in editFields) {
      const actionCell = element("td");
      actionCell.appendChild(actionButton("Edit", () => showAdminEditForm(resource, row)));
      tr.appendChild(actionCell);
    }
    return tr;
  });
}

const editFields = {
  categories: ["name", "slug", "description", "is_active"],
  products: ["category_id", "sku", "name", "description", "image_url", "unit_price", "is_active"],
  "raw-materials": ["sku", "name", "unit_of_measure", "reorder_level", "is_active"],
  bom: ["quantity_required"],
  suppliers: ["name", "email", "phone", "address", "is_active"]
};

async function loadOptionsForForm() {
  const [categories, products, materials, suppliers] = await Promise.all([
    api("/admin/categories"), api("/admin/products"),
    api("/admin/raw-materials"), api("/admin/suppliers")
  ]);
  return { categories, products, materials, suppliers };
}

async function showAdminCreateForm(resource) {
  if (resource === "employees") return showEmployeeInviteForm();
  if (resource === "purchase-orders") return showPurchaseOrderForm();
  const spec = formFields[resource];
  if (!spec) return;
  try {
    const options = await loadOptionsForForm();
    mountAdminForm(resource, null, spec, options);
  } catch (error) {
    showMessage(error.message, true);
  }
}

async function showAdminEditForm(resource, row) {
  try {
    const options = await loadOptionsForForm();
    mountAdminForm(resource, row, formFields[resource], options);
  } catch (error) {
    showMessage(error.message, true);
  }
}

const formFields = {
  categories: [
    { key: "name", label: "Name", required: true },
    { key: "slug", label: "Slug", required: true },
    { key: "description", label: "Description", type: "textarea" },
    { key: "is_active", label: "Active", type: "checkbox", defaultValue: true }
  ],
  products: [
    { key: "category_id", label: "Category", type: "select", options: "categories", value: "id", text: "name", required: true },
    { key: "sku", label: "SKU", required: true },
    { key: "name", label: "Name", required: true },
    { key: "description", label: "Description", type: "textarea" },
    { key: "image_url", label: "Image URL", type: "url" },
    { key: "unit_price", label: "Unit price (PKR)", type: "number", min: "0", step: "0.01", required: true },
    { key: "is_active", label: "Active", type: "checkbox", defaultValue: true }
  ],
  "raw-materials": [
    { key: "sku", label: "SKU", required: true },
    { key: "name", label: "Name", required: true },
    { key: "unit_of_measure", label: "Unit of measure", required: true },
    { key: "reorder_level", label: "Reorder level", type: "number", min: "0", step: "0.0001", defaultValue: "0" },
    { key: "is_active", label: "Active", type: "checkbox", defaultValue: true }
  ],
  bom: [
    { key: "product_id", label: "Product", type: "select", options: "products", value: "id", text: "name", required: true },
    { key: "raw_material_id", label: "Raw material", type: "select", options: "materials", value: "id", text: "name", required: true },
    { key: "quantity_required", label: "Quantity required per product", type: "number", min: "0.0001", step: "0.0001", required: true }
  ],
  suppliers: [
    { key: "supplier_code", label: "Supplier code", required: true },
    { key: "name", label: "Name", required: true },
    { key: "email", label: "Email", type: "email" },
    { key: "phone", label: "Phone" },
    { key: "address", label: "Address JSON", type: "textarea", defaultValue: "{}" },
    { key: "is_active", label: "Active", type: "checkbox", defaultValue: true }
  ]
};

function mountAdminForm(resource, row, fields, options) {
  const content = byId("admin-data-content");
  const form = element("form", "panel p-3 mb-3");
  form.appendChild(element("h4", "h6", row ? `Edit ${resourceLabel(resource)}` : `Add ${resourceLabel(resource)}`));
  fields.forEach(field => {
    const wrap = element("div", "mb-2");
    const label = element("label", "form-label", field.label);
    const input = field.type === "textarea"
      ? element("textarea", "form-control")
      : field.type === "select" ? element("select", "form-select") : element("input", "form-control");
    input.name = field.key;
    if (field.type === "textarea") input.rows = 2;
    else if (field.type === "checkbox") input.type = "checkbox";
    else if (field.type !== "select") input.type = field.type || "text";
    if (field.type === "number") {
      input.min = field.min || "0";
      input.step = field.step || "any";
    }
    if (field.type === "select") {
      (options[field.options] || []).forEach(optionRow => {
        const option = element("option", "", optionRow[field.text]);
        option.value = optionRow[field.value];
        input.appendChild(option);
      });
    }
    if (field.required) input.required = true;
    const existing = row?.[field.key];
    if (field.type === "checkbox") input.checked = existing ?? field.defaultValue ?? false;
    else input.value = existing == null ? (field.defaultValue || "") : typeof existing === "object" ? JSON.stringify(existing) : String(existing);
    wrap.append(label, input);
    form.appendChild(wrap);
  });
  const save = element("button", "btn-dark me-2", row ? "Save changes" : "Create");
  save.type = "submit";
  const close = element("button", "btn btn-outline-secondary", "Close");
  close.type = "button";
  close.addEventListener("click", () => form.remove());
  form.append(save, close);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const values = {};
    for (const field of fields) {
      const input = form.elements.namedItem(field.key);
      let value = field.type === "checkbox" ? input.checked : input.value.trim();
      if (field.type === "number") value = Number(value);
      if (field.key === "address") {
        try { value = JSON.parse(value || "{}"); }
        catch { showMessage("Address must be valid JSON.", true); return; }
      }
      if (["description", "image_url", "email", "phone", "department", "job_title"].includes(field.key) && value === "") value = null;
      values[field.key] = value;
    }
    if (!row && resource === "categories" && !values.slug) {
      values.slug = values.name.toLowerCase().trim().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
    }
    try {
      await api(row ? `/admin/${resource}/${row.id}` : `/admin/${resource}`, {
        method: row ? "PATCH" : "POST",
        body: values
      });
      showMessage(row ? "Record updated." : "Record created.");
      await loadAdminResource(resource);
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  content.prepend(form);
}

function showEmployeeInviteForm() {
  const form = element("form", "panel p-3 mb-3");
  form.appendChild(element("h4", "h6", "Invite employee"));
  const fields = [
    ["email", "Email", "email"], ["fullName", "Full name", "text"],
    ["employeeNumber", "Employee number", "text"], ["department", "Department", "text"],
    ["jobTitle", "Job title", "text"], ["hiredAt", "Hire date", "date"]
  ];
  fields.forEach(([name, labelText, type]) => {
    const wrap = element("div", "mb-2");
    wrap.appendChild(element("label", "form-label", labelText));
    const input = element("input", "form-control");
    input.name = name;
    input.type = type;
    if (["email", "fullName", "employeeNumber"].includes(name)) input.required = true;
    wrap.appendChild(input);
    form.appendChild(wrap);
  });
  const submit = element("button", "btn-dark me-2", "Send invite");
  submit.type = "submit";
  const close = element("button", "btn btn-outline-secondary", "Close");
  close.type = "button";
  close.addEventListener("click", () => form.remove());
  form.append(submit, close);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const body = Object.fromEntries(new FormData(form).entries());
    try {
      await api("/admin/employees", { method: "POST", body });
      showMessage("Employee invitation sent.");
      await loadAdminResource("employees");
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  byId("admin-data-content").prepend(form);
}

async function showPurchaseOrderForm() {
  try {
    const [suppliers, materials] = await Promise.all([api("/admin/suppliers"), api("/admin/raw-materials")]);
    const form = element("form", "panel p-3 mb-3");
    form.appendChild(element("h4", "h6", "Create purchase order"));
    const supplier = element("select", "form-select mb-2");
    supplier.required = true;
    supplier.appendChild(element("option", "", "Select supplier"));
    suppliers.filter(item => item.is_active).forEach(item => {
      const option = element("option", "", item.name);
      option.value = item.id;
      supplier.appendChild(option);
    });
    form.append(element("label", "form-label", "Supplier"), supplier);
    const expected = element("input", "form-control mb-2");
    expected.type = "date";
    form.append(element("label", "form-label", "Expected date"), expected);
    const lineList = element("div");
    const addLine = () => {
      const line = element("div", "row g-2 mb-2");
      const material = element("select", "form-select col");
      material.required = true;
      materials.filter(item => item.is_active).forEach(item => {
        const option = element("option", "", `${item.name} (${item.unit_of_measure})`);
        option.value = item.id;
        material.appendChild(option);
      });
      const quantity = element("input", "form-control col");
      quantity.type = "number"; quantity.min = "0.0001"; quantity.step = "0.0001"; quantity.placeholder = "Quantity"; quantity.required = true;
      const price = element("input", "form-control col");
      price.type = "number"; price.min = "0"; price.step = "0.0001"; price.placeholder = "Unit price (PKR)"; price.required = true;
      line.append(material, quantity, price);
      lineList.appendChild(line);
    };
    addLine();
    const more = element("button", "btn btn-sm btn-outline-secondary me-2", "Add line");
    more.type = "button";
    more.addEventListener("click", addLine);
    const submit = element("button", "btn-dark me-2", "Save draft purchase order");
    submit.type = "submit";
    const close = element("button", "btn btn-outline-secondary", "Close");
    close.type = "button"; close.addEventListener("click", () => form.remove());
    form.append(lineList, more, submit, close);
    form.addEventListener("submit", async event => {
      event.preventDefault();
      const lines = [...lineList.children].map(line => ({
        rawMaterialId: line.children[0].value,
        quantityOrdered: Number(line.children[1].value),
        unitPrice: Number(line.children[2].value)
      }));
      try {
        form.dataset.requestKey ||= crypto.randomUUID();
        await api("/admin/purchase-orders", {
          method: "POST",
          body: {
            supplierId: supplier.value,
            expectedAt: expected.value || null,
            requestKey: form.dataset.requestKey,
            lines
          }
        });
        showMessage("Draft purchase order created.");
        await loadAdminResource("purchase-orders");
      } catch (error) {
        showMessage(error.message, true);
      }
    });
    byId("admin-data-content").prepend(form);
  } catch (error) {
    showMessage(error.message, true);
  }
}

function renderPurchaseOrders(orders, materials) {
  const wrapper = element("div");
  const table = makeTable(["PO", "Supplier", "Status", "Expected", "Items", "Actions"], orders, order => {
    const tr = element("tr");
    [
      order.po_number,
      relationText(order.suppliers),
      order.status,
      order.expected_at || "—",
      (order.purchase_order_items || []).length
    ].forEach(value => tr.appendChild(element("td", "", value)));
    const actions = element("td");
    if (order.status === "draft") actions.appendChild(actionButton("Submit", async () => {
      try {
        await api(`/admin/purchase-orders/${order.id}/submit`, { method: "POST", body: {} });
        await loadAdminResource("purchase-orders");
      } catch (error) { showMessage(error.message, true); }
    }));
    if (["submitted", "partially_received"].includes(order.status)) {
      actions.appendChild(actionButton("Receive goods", () => showGoodsReceiptForm(order, materials)));
      actions.appendChild(actionButton("Cancel", async () => {
        if (!confirm(`Cancel ${order.po_number}? Received stock will remain recorded.`)) return;
        try {
          await api(`/admin/purchase-orders/${order.id}/cancel`, { method: "POST", body: {} });
          await loadAdminResource("purchase-orders");
        } catch (error) { showMessage(error.message, true); }
      }));
    }
    tr.appendChild(actions);
    return tr;
  });
  wrapper.appendChild(table);
  return wrapper;
}

function showGoodsReceiptForm(order, materials) {
  const form = element("form", "panel p-3 mb-3");
  form.appendChild(element("h4", "h6", `Receive goods for ${order.po_number}`));
  const lines = element("div");
  (order.purchase_order_items || []).forEach(item => {
    const row = element("div", "row g-2 align-items-end mb-2");
    row.dataset.purchaseOrderItemId = item.id;
    const materialName = materials.find(material => material.id === item.raw_material_id)?.name || item.raw_material_id;
    row.appendChild(element("div", "col-md-4", `${materialName} · ordered ${item.quantity_ordered} ${item.unit_of_measure_snapshot}`));
    [["Quantity received", "received"], ["Quantity accepted", "accepted"]].forEach(([labelText, key]) => {
      const wrap = element("div", "col-md-4");
      wrap.appendChild(element("label", "form-label", labelText));
      const input = element("input", "form-control");
      input.type = "number"; input.min = "0"; input.step = "0.0001";
      input.dataset.receiptField = key;
      wrap.appendChild(input);
      row.appendChild(wrap);
    });
    lines.appendChild(row);
  });
  const reference = element("input", "form-control mb-2");
  reference.maxLength = 200;
  reference.placeholder = "Supplier delivery reference (optional)";
  const submit = element("button", "btn-dark me-2", "Post receipt");
  submit.type = "submit";
  const close = element("button", "btn btn-outline-secondary", "Close");
  close.type = "button"; close.addEventListener("click", () => form.remove());
  form.append(lines, reference, submit, close);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const receiptLines = [...lines.children].map(row => {
      const received = Number(row.querySelector('[data-receipt-field="received"]').value);
      const accepted = Number(row.querySelector('[data-receipt-field="accepted"]').value);
      return {
        purchaseOrderItemId: row.dataset.purchaseOrderItemId,
        quantityReceived: received,
        quantityAccepted: accepted,
        quantityRejected: received - accepted
      };
    }).filter(line => line.quantityReceived > 0);
    if (!receiptLines.length
      || receiptLines.some(line => line.quantityAccepted < 0
        || line.quantityAccepted > line.quantityReceived)) {
      showMessage("Enter a positive received quantity and an accepted quantity no greater than received.", true);
      return;
    }
    try {
      form.dataset.requestKey ||= crypto.randomUUID();
      await api(`/admin/purchase-orders/${order.id}/receive`, {
        method: "POST",
        body: {
          requestKey: form.dataset.requestKey,
          supplierDeliveryReference: reference.value,
          lines: receiptLines
        }
      });
      showMessage("Goods receipt posted; accepted stock and weighted-average cost were updated.");
      await loadAdminResource("purchase-orders");
    } catch (error) {
      showMessage(error.message, true);
    }
  });
  byId("admin-data-content").prepend(form);
}

function renderGoodsReceipts(receipts, openOrders) {
  const wrapper = element("div");
  const table = makeTable(["Receipt", "Purchase order", "Status", "Received", "Lines"], receipts, receipt => {
    const tr = element("tr");
    [
      receipt.receipt_number,
      receipt.purchase_order_id,
      receipt.status,
      new Date(receipt.received_at).toLocaleDateString(),
      (receipt.goods_receipt_items || []).length
    ].forEach(value => tr.appendChild(element("td", "", value)));
    return tr;
  });
  wrapper.appendChild(table);
  if (!openOrders.length) wrapper.appendChild(element("p", "text-muted mt-3", "No submitted purchase orders are awaiting receipt."));
  return wrapper;
}

async function loadNotifications() {
  try {
    const notifications = await api("/notifications");
    showMessage(notifications.filter(item => !item.read_at).map(item => item.title).slice(0, 3).join(" · ") || "No new notifications.");
  } catch (error) {
    showMessage(error.message, true);
  }
}

async function downloadCurrentCsv(event) {
  event.preventDefault();
  try {
    const response = await fetch(`${API}/admin/reports?type=${encodeURIComponent(activeAdminResource)}&format=csv`, {
      headers: await authHeaders()
    });
    if (!response.ok) {
      const result = await response.json();
      throw new ApiError(response.status, result.error);
    }
    const blob = await response.blob();
    const url = URL.createObjectURL(blob);
    const anchor = element("a");
    anchor.href = url;
    anchor.download = `paperly-${activeAdminResource}.csv`;
    anchor.click();
    URL.revokeObjectURL(url);
  } catch (error) {
    showMessage(error.message, true);
  }
}

async function authHeaders() {
  const supabase = await getClient();
  const { data, error } = await supabase.auth.getSession();
  if (error) throw error;
  return data.session?.access_token
    ? { Authorization: `Bearer ${data.session.access_token}` }
    : {};
}

document.addEventListener("DOMContentLoaded", () => {
  initAuthentication();
  initLogout();
  initCustomerStore();
  if (pageName() === "admin.html") {
    initAdmin().catch(error => setAdminError(error));
  } else if (pageName() === "employee.html") {
    initEmployee().catch(error => showMessage(error.message, true));
  }
});
