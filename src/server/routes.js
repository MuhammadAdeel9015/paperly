import { Router } from "express";
import { requireAuth, requireRole } from "./auth.js";
import {
  createAnonClient,
  createServiceClient,
  getPublicSupabaseConfig,
  HttpError,
  throwDatabaseError
} from "./supabase.js";

const router = Router();

function dataOrThrow(result) {
  if (result.error) throwDatabaseError(result.error);
  return result.data;
}

function requireObject(value, label) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new HttpError(400, `${label} must be an object.`);
  }
}

function pickFields(value, allowed, label) {
  requireObject(value, label);
  const keys = Object.keys(value);
  if (!keys.length || keys.some(key => !allowed.includes(key))) {
    throw new HttpError(400, `${label} contains missing or unsupported fields.`);
  }
  return value;
}

function isUuid(value) {
  return typeof value === "string"
    && /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function optionalSupplierDeliveryReference(value) {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string") {
    throw new HttpError(400, "Supplier delivery reference must be a string.");
  }
  if ([...value].length > 200) {
    throw new HttpError(400, "Supplier delivery reference must be 200 characters or fewer.");
  }
  return value;
}

function csvCell(value) {
  const text = value == null ? "" : String(value);
  const safe = /^[\s]*[=+\-@]/.test(text) ? `'${text}` : text;
  return `"${safe.replaceAll('"', '""')}"`;
}

function toCsv(rows) {
  if (!Array.isArray(rows) || rows.length === 0) return "";
  const columns = [...new Set(rows.flatMap(row => Object.keys(row)))];
  return [
    columns.map(csvCell).join(","),
    ...rows.map(row => columns.map(column => csvCell(row[column])).join(","))
  ].join("\r\n");
}

const adminLists = {
  customers: {
    table: "profiles",
    select: "id,full_name,phone,created_at,disabled_at",
    filter: query => query.eq("role", "customer")
  },
  employees: {
    table: "employees",
    select: "id,profile_id,employee_number,department,job_title,hired_at,is_active,profiles(full_name,phone)"
  },
  categories: {
    table: "categories",
    select: "id,name,slug,description,is_active,created_at"
  },
  products: {
    table: "products",
    select: "id,category_id,sku,name,description,image_url,unit_price,is_active,categories(name,slug),inventory_balances(quantity_on_hand,quantity_reserved)"
  },
  "raw-materials": {
    table: "raw_materials",
    select: "id,sku,name,unit_of_measure,reorder_level,is_active,inventory_balances(quantity_on_hand,quantity_reserved,average_unit_cost,inventory_value)"
  },
  inventory: {
    table: "inventory_balances",
    select: "id,product_id,raw_material_id,quantity_on_hand,quantity_reserved,average_unit_cost,inventory_value,products(name,sku),raw_materials(name,sku,unit_of_measure)"
  },
  bom: {
    table: "bill_of_materials",
    select: "id,product_id,raw_material_id,quantity_required,products(name,sku),raw_materials(name,sku,unit_of_measure)"
  },
  "production-tasks": {
    table: "production_tasks",
    select: "id,order_id,order_item_id,product_id,assigned_employee_id,quantity,quantity_completed,task_status,due_date,priority,instructions,orders(order_number,status),order_items(product_name_snapshot),employees(employee_number,profiles(full_name))"
  },
  suppliers: {
    table: "suppliers",
    select: "id,supplier_code,name,email,phone,address,is_active,created_at"
  },
  "purchase-order-history": {
    table: "purchase_order_history",
    select: "id,purchase_order_id,changed_by,old_status,new_status,note,created_at"
  },
  "purchase-orders": {
    table: "purchase_orders",
    select: "id,po_number,supplier_id,status,currency,ordered_at,expected_at,created_by,suppliers(name),purchase_order_items(id,line_number,raw_material_id,quantity_ordered,unit_of_measure_snapshot,unit_price)"
  },
  "goods-receipts": {
    table: "goods_receipts",
    select: "id,receipt_number,purchase_order_id,status,received_at,supplier_delivery_reference,received_by,goods_receipt_items(id,line_number,purchase_order_item_id,raw_material_id,quantity_received,quantity_accepted,quantity_rejected)"
  }
};

const adminCreates = {
  categories: ["name", "slug", "description", "is_active"],
  products: ["category_id", "sku", "name", "description", "image_url", "unit_price", "is_active"],
  "raw-materials": ["sku", "name", "unit_of_measure", "reorder_level", "is_active"],
  bom: ["product_id", "raw_material_id", "quantity_required"],
  suppliers: ["supplier_code", "name", "email", "phone", "address", "is_active"]
};

const adminUpdates = {
  categories: ["name", "slug", "description", "is_active"],
  products: ["category_id", "sku", "name", "description", "image_url", "unit_price", "is_active"],
  "raw-materials": ["sku", "name", "unit_of_measure", "reorder_level", "is_active"],
  bom: ["quantity_required"],
  suppliers: ["name", "email", "phone", "address", "is_active"]
};

router.get("/api/v1/health", (_request, response) => {
  response.status(200).json({ status: "ok" });
});

router.get("/api/v1/config", (_request, response) => {
  response.json(getPublicSupabaseConfig());
});

router.get("/api/v1/catalog", async (request, response) => {
  const client = createAnonClient();
  const result = await client.rpc("product_catalog");
  let products = dataOrThrow(result) || [];
  const search = String(request.query.search || "").trim().toLowerCase();
  const categoryId = String(request.query.categoryId || "");

  if (search) {
    products = products.filter(product =>
      `${product.name} ${product.description || ""} ${product.sku}`
        .toLowerCase()
        .includes(search)
    );
  }
  if (categoryId && categoryId !== "all") {
    products = products.filter(product => product.category_id === categoryId);
  }

  response.json(products.map(product => {
    const { available_quantity: availableQuantity, ...catalogProduct } = product;
    return {
      ...catalogProduct,
      is_available: typeof product.is_available === "boolean"
        ? product.is_available
        : Number(availableQuantity) > 0
    };
  }));
});

router.get("/api/v1/delivery-fee", async (_request, response) => {
  const result = await createAnonClient().rpc("customer_delivery_fee");
  const deliveryFeePkr = dataOrThrow(result);
  if (typeof deliveryFeePkr !== "number" || deliveryFeePkr !== 150) {
    throw new HttpError(503, "Delivery pricing is unavailable.");
  }
  response.json({ deliveryFeePkr });
});

router.get("/api/v1/auth/me", requireAuth, (request, response) => {
  response.json({
    user: {
      id: request.auth.user.id,
      email: request.auth.user.email
    },
    profile: request.auth.profile
  });
});

router.get("/api/v1/customer/profile", requireAuth, requireRole("customer"), (request, response) => {
  response.json(request.auth.profile);
});

router.patch("/api/v1/customer/profile", requireAuth, requireRole("customer"), async (request, response) => {
  const fields = pickFields(request.body, ["full_name", "phone"], "Profile");
  if (fields.full_name !== undefined
    && (typeof fields.full_name !== "string" || !fields.full_name.trim())) {
    throw new HttpError(400, "A valid full name is required.");
  }
  if (fields.phone !== undefined && typeof fields.phone !== "string") {
    throw new HttpError(400, "Phone must be a string.");
  }

  const result = await request.auth.supabase
    .from("profiles")
    .update({ ...fields, updated_at: new Date().toISOString() })
    .eq("id", request.auth.user.id)
    .select("id,full_name,phone,role")
    .single();
  response.json(dataOrThrow(result));
});

router.get("/api/v1/customer/orders", requireAuth, requireRole("customer"), async (request, response) => {
  const result = await request.auth.supabase
    .from("orders")
    .select("id,order_number,status,subtotal,delivery_fee,total,currency,shipping_address,created_at,order_items(id,product_id,product_name_snapshot,quantity,unit_price),order_history(old_status,new_status,note,created_at)")
    .order("created_at", { ascending: false });
  response.json(dataOrThrow(result));
});

router.post("/api/v1/customer/orders", requireAuth, requireRole("customer"), async (request, response) => {
  const body = request.body || {};
  if (!Array.isArray(body.items) || !isUuid(body.requestKey)) {
    throw new HttpError(400, "Order items and a UUID request key are required.");
  }
  if (!body.shippingAddress || typeof body.shippingAddress !== "object" || Array.isArray(body.shippingAddress)) {
    throw new HttpError(400, "A valid shipping address is required.");
  }

  const addressLine = typeof body.shippingAddress.address_line1 === "string"
    ? body.shippingAddress.address_line1.trim()
    : "";
  const city = typeof body.shippingAddress.city === "string"
    ? body.shippingAddress.city.trim()
    : "";
  const suppliedPostalCode = body.shippingAddress.postal_code;
  if (suppliedPostalCode != null && typeof suppliedPostalCode !== "string") {
    throw new HttpError(400, "Postal code must be a string.");
  }
  const postalCode = typeof suppliedPostalCode === "string"
    ? suppliedPostalCode.trim()
    : null;

  if (!addressLine) throw new HttpError(400, "Delivery address is required.");
  if (!city) throw new HttpError(400, "City is required.");
  if (postalCode !== null && !/^[0-9]{5}$/.test(postalCode)) {
    throw new HttpError(400, "Postal code must be exactly 5 digits.");
  }

  const items = body.items.map(item => ({
    product_id: item?.productId,
    quantity: item?.quantity
  }));
  const result = await request.auth.supabase.rpc("place_customer_order", {
    p_items: items,
    p_request_key: body.requestKey,
    p_shipping_address: {
      address_line1: addressLine,
      city,
      postal_code: postalCode || null
    }
  });
  const orderId = dataOrThrow(result);
  response.status(201).json({ id: orderId });
});

router.get("/api/v1/employee/profile", requireAuth, requireRole("employee"), async (request, response) => {
  const result = await request.auth.supabase
    .from("employees")
    .select("id,profile_id,employee_number,department,job_title,hired_at,is_active,profiles(full_name,phone)")
    .eq("profile_id", request.auth.user.id)
    .maybeSingle();
  const employee = dataOrThrow(result);
  if (!employee || !employee.is_active) {
    throw new HttpError(403, "The employee account is inactive.");
  }
  response.json(employee);
});

router.get("/api/v1/employee/tasks", requireAuth, requireRole("employee"), async (request, response) => {
  const result = await request.auth.supabase
    .from("production_tasks")
    .select("id,order_id,order_item_id,product_id,quantity,quantity_completed,task_status,due_date,priority,instructions,orders(order_number,status),order_items(product_name_snapshot),products(name,sku)")
    .order("due_date", { ascending: true });
  response.json(dataOrThrow(result));
});

router.get("/api/v1/employee/tasks/:taskId/history", requireAuth, requireRole("employee"), async (request, response) => {
  if (!isUuid(request.params.taskId)) throw new HttpError(400, "Invalid task id.");
  const result = await request.auth.supabase
    .from("production_task_history")
    .select("id,event_type,old_status,new_status,old_quantity_completed,new_quantity_completed,note,created_at")
    .eq("production_task_id", request.params.taskId)
    .order("created_at", { ascending: false });
  response.json(dataOrThrow(result));
});

router.post("/api/v1/employee/tasks/:taskId/progress", requireAuth, requireRole("employee"), async (request, response) => {
  const { quantityCompleted, status, note } = request.body || {};
  if (!isUuid(request.params.taskId)
    || !Number.isInteger(quantityCompleted)
    || !["in_progress", "completed"].includes(status)) {
    throw new HttpError(400, "Invalid task progress.");
  }
  const result = await request.auth.supabase.rpc("update_production_task_progress", {
    p_task_id: request.params.taskId,
    p_quantity_completed: quantityCompleted,
    p_task_status: status,
    p_note: typeof note === "string" ? note.slice(0, 1000) : null
  });
  response.json({ taskId: dataOrThrow(result) });
});

router.post("/api/v1/employee/tasks/:taskId/material-usage", requireAuth, requireRole("employee"), async (request, response) => {
  const body = request.body || {};
  if (!isUuid(request.params.taskId)
    || !isUuid(body.rawMaterialId)
    || !isUuid(body.idempotencyKey)
    || !Number.isFinite(body.quantity)
    || body.quantity <= 0
    || !["consumption", "wastage"].includes(body.type)) {
    throw new HttpError(400, "Invalid material usage request.");
  }
  const result = await request.auth.supabase.rpc("record_material_usage", {
    p_task_id: request.params.taskId,
    p_raw_material_id: body.rawMaterialId,
    p_quantity: body.quantity,
    p_usage_type: body.type,
    p_reason_code: body.type === "wastage" ? body.reasonCode : null,
    p_idempotency_key: body.idempotencyKey,
    p_note: typeof body.note === "string" ? body.note.slice(0, 1000) : null
  });
  response.status(201).json({ transactionId: dataOrThrow(result) });
});

router.get("/api/v1/employee/tasks/:taskId/materials", requireAuth, requireRole("employee"), async (request, response) => {
  if (!isUuid(request.params.taskId)) throw new HttpError(400, "Invalid task id.");
  const taskResult = await request.auth.supabase
    .from("production_tasks")
    .select("order_id,order_item_id")
    .eq("id", request.params.taskId)
    .single();
  const task = dataOrThrow(taskResult);
  const result = await request.auth.supabase
    .from("order_material_allocations")
    .select("order_item_id,raw_material_id,required_quantity,consumed_quantity,wasted_quantity,released_quantity,raw_materials(name,sku,unit_of_measure)")
    .eq("order_id", task.order_id)
    .eq("order_item_id", task.order_item_id);
  const allocations = dataOrThrow(result);
  response.json(allocations);
});

router.get("/api/v1/notifications", requireAuth, async (request, response) => {
  const result = await request.auth.supabase
    .from("notifications")
    .select("id,notification_type,title,body,order_id,production_task_id,read_at,created_at")
    .order("created_at", { ascending: false })
    .limit(50);
  response.json(dataOrThrow(result));
});

router.patch("/api/v1/notifications/:notificationId/read", requireAuth, async (request, response) => {
  if (!isUuid(request.params.notificationId)) {
    throw new HttpError(400, "Invalid notification id.");
  }
  const result = await request.auth.supabase
    .from("notifications")
    .update({ read_at: new Date().toISOString() })
    .eq("id", request.params.notificationId)
    .select("id,read_at")
    .single();
  response.json(dataOrThrow(result));
});

router.get("/api/v1/admin/overview", requireAuth, requireRole("admin"), async (request, response) => {
  const result = await request.auth.supabase.rpc("admin_dashboard_metrics");
  response.json(dataOrThrow(result));
});

router.get("/api/v1/admin/orders", requireAuth, requireRole("admin"), async (request, response) => {
  const result = await request.auth.supabase
    .from("orders")
    .select("id,order_number,customer_id,status,subtotal,total,currency,created_at,updated_at,profiles(full_name),order_items(id,product_id,product_name_snapshot,quantity,unit_price)")
    .order("created_at", { ascending: false })
    .limit(500);
  response.json(dataOrThrow(result));
});

router.post("/api/v1/admin/orders/:orderId/process", requireAuth, requireRole("admin"), async (request, response) => {
  const assignments = request.body?.assignments;
  if (!isUuid(request.params.orderId) || !Array.isArray(assignments)) {
    throw new HttpError(400, "Valid task assignments are required.");
  }
  const result = await request.auth.supabase.rpc("begin_order_processing", {
    p_order_id: request.params.orderId,
    p_assignments: assignments.map(assignment => ({
      order_item_id: assignment?.orderItemId,
      assigned_employee_id: assignment?.employeeId,
      due_date: assignment?.dueDate,
      priority: assignment?.priority || "normal",
      instructions: typeof assignment?.instructions === "string"
        ? assignment.instructions.slice(0, 2000)
        : null
    }))
  });
  response.json({ orderId: dataOrThrow(result), status: "processing" });
});

router.post("/api/v1/admin/inventory/adjustments", requireAuth, requireRole("admin"), async (request, response) => {
  const body = request.body || {};
  if (!isUuid(body.inventoryBalanceId)
    || !isUuid(body.idempotencyKey)
    || !Number.isFinite(body.quantityDelta)
    || body.quantityDelta === 0
    || typeof body.note !== "string"
    || !body.note.trim()
    || body.note.length > 1000
    || (body.quantityDelta > 0
      && (!Number.isFinite(body.unitCost) || body.unitCost < 0))
    || (body.quantityDelta < 0 && body.unitCost !== undefined && body.unitCost !== null)) {
    throw new HttpError(400, "A balance, non-zero quantity, reason, idempotency key, and valid cost are required.");
  }
  const result = await request.auth.supabase.rpc("adjust_inventory_balance", {
    p_inventory_balance_id: body.inventoryBalanceId,
    p_quantity_delta: body.quantityDelta,
    p_unit_cost: body.quantityDelta > 0 ? body.unitCost : null,
    p_idempotency_key: body.idempotencyKey,
    p_note: body.note.trim()
  });
  response.status(201).json({ transactionId: dataOrThrow(result) });
});

for (const [action, rpc] of [
  ["cancel", "cancel_order"],
  ["dispatch", "dispatch_order"],
  ["deliver", "deliver_order"]
]) {
  router.post(`/api/v1/admin/orders/:orderId/${action}`, requireAuth, requireRole("admin"), async (request, response) => {
    if (!isUuid(request.params.orderId)) throw new HttpError(400, "Invalid order id.");
    const args = { p_order_id: request.params.orderId };
    if (action === "cancel") {
      args.p_note = typeof request.body?.note === "string"
        ? request.body.note.slice(0, 1000)
        : null;
    }
    const result = await request.auth.supabase.rpc(rpc, args);
    response.json({ orderId: dataOrThrow(result), status: action });
  });
}

router.get("/api/v1/admin/employees", requireAuth, requireRole("admin"), async (request, response) => {
  const result = await request.auth.supabase
    .from("employees")
    .select(adminLists.employees.select)
    .order("employee_number");
  response.json(dataOrThrow(result));
});

router.post("/api/v1/admin/employees", requireAuth, requireRole("admin"), async (request, response) => {
  const { email, fullName, employeeNumber, department, jobTitle, hiredAt } = request.body || {};
  if (typeof email !== "string" || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)
    || typeof fullName !== "string" || !fullName.trim()
    || typeof employeeNumber !== "string" || !employeeNumber.trim()) {
    throw new HttpError(400, "A valid email, name, and employee number are required.");
  }

  const service = createServiceClient();
  const inviteResult = await service.auth.admin.inviteUserByEmail(email.trim(), {
    data: { full_name: fullName.trim() }
  });
  if (inviteResult.error || !inviteResult.data.user) {
    throwDatabaseError(inviteResult.error || { status: 503 });
  }

  const userId = inviteResult.data.user.id;
  const profileResult = await service
    .from("profiles")
    .update({ role: "employee", full_name: fullName.trim() })
    .eq("id", userId)
    .select("id")
    .single();

  if (profileResult.error) {
    const cleanupResult = await service.auth.admin.deleteUser(userId);
    if (cleanupResult.error) {
      throw new HttpError(503, "Employee provisioning failed and requires administrator cleanup.");
    }
    throwDatabaseError(profileResult.error);
  }

  const employeeResult = await service
    .from("employees")
    .insert({
      profile_id: userId,
      employee_number: employeeNumber.trim(),
      department: typeof department === "string" ? department.trim() : null,
      job_title: typeof jobTitle === "string" ? jobTitle.trim() : null,
      hired_at: hiredAt || null
    })
    .select("id,profile_id,employee_number,department,job_title,hired_at,is_active")
    .single();

  if (employeeResult.error) {
    const cleanupResult = await service.auth.admin.deleteUser(userId);
    if (cleanupResult.error) {
      throw new HttpError(503, "Employee provisioning failed and requires administrator cleanup.");
    }
    throwDatabaseError(employeeResult.error);
  }
  response.status(201).json(dataOrThrow(employeeResult));
});

router.patch("/api/v1/admin/employees/:employeeId", requireAuth, requireRole("admin"), async (request, response) => {
  if (!isUuid(request.params.employeeId)) throw new HttpError(400, "Invalid employee id.");
  const fields = pickFields(request.body, ["department", "job_title", "is_active"], "Employee");
  if (fields.is_active !== undefined && typeof fields.is_active !== "boolean") {
    throw new HttpError(400, "Employee active status must be true or false.");
  }
  for (const field of ["department", "job_title"]) {
    if (fields[field] !== undefined
      && fields[field] !== null
      && (typeof fields[field] !== "string" || fields[field].length > 120)) {
      throw new HttpError(400, `${field} must be a short text value.`);
    }
  }
  const result = await request.auth.supabase
    .from("employees")
    .update({ ...fields, updated_at: new Date().toISOString() })
    .eq("id", request.params.employeeId)
    .select("id,profile_id,employee_number,department,job_title,hired_at,is_active")
    .single();
  response.json(dataOrThrow(result));
});

router.post("/api/v1/admin/purchase-orders", requireAuth, requireRole("admin"), async (request, response) => {
  const body = request.body || {};
  if (!isUuid(body.supplierId)
    || !isUuid(body.requestKey)
    || !Array.isArray(body.lines)
    || body.lines.length < 1
    || body.lines.length > 100) {
    throw new HttpError(400, "A supplier, request key, and purchase-order lines are required.");
  }
  const lines = body.lines.map(line => ({
    raw_material_id: line?.rawMaterialId,
    quantity_ordered: line?.quantityOrdered,
    unit_price: line?.unitPrice
  }));
  if (lines.some(line =>
    !isUuid(line.raw_material_id)
    || !Number.isFinite(line.quantity_ordered)
    || line.quantity_ordered <= 0
    || !Number.isFinite(line.unit_price)
    || line.unit_price < 0
  )) {
    throw new HttpError(400, "Purchase-order quantities and prices are invalid.");
  }

  const result = await request.auth.supabase.rpc("create_purchase_order", {
    p_supplier_id: body.supplierId,
    p_expected_at: body.expectedAt || null,
    p_lines: lines,
    p_request_key: body.requestKey
  });
  response.status(201).json({ purchaseOrderId: dataOrThrow(result) });
});

for (const [action, rpc] of [
  ["submit", "submit_purchase_order"],
  ["cancel", "cancel_purchase_order"]
]) {
  router.post(`/api/v1/admin/purchase-orders/:purchaseOrderId/${action}`, requireAuth, requireRole("admin"), async (request, response) => {
    if (!isUuid(request.params.purchaseOrderId)) {
      throw new HttpError(400, "Invalid purchase-order id.");
    }
    const result = await request.auth.supabase.rpc(rpc, {
      p_purchase_order_id: request.params.purchaseOrderId
    });
    response.json({ purchaseOrderId: dataOrThrow(result), status: action });
  });
}

router.post("/api/v1/admin/purchase-orders/:purchaseOrderId/receive", requireAuth, requireRole("admin"), async (request, response) => {
  if (!isUuid(request.params.purchaseOrderId)
    || !isUuid(request.body?.requestKey)
    || !Array.isArray(request.body?.lines)) {
    throw new HttpError(400, "A request key and receipt lines are required.");
  }
  const result = await request.auth.supabase.rpc("post_goods_receipt", {
    p_purchase_order_id: request.params.purchaseOrderId,
    p_request_key: request.body.requestKey,
    p_lines: request.body.lines.map(line => ({
      purchase_order_item_id: line?.purchaseOrderItemId,
      quantity_received: line?.quantityReceived,
      quantity_accepted: line?.quantityAccepted,
      quantity_rejected: line?.quantityRejected
    })),
    p_supplier_delivery_reference: optionalSupplierDeliveryReference(
      request.body?.supplierDeliveryReference
    )
  });
  response.status(201).json({ receiptId: dataOrThrow(result) });
});

router.get("/api/v1/admin/reports", requireAuth, requireRole("admin"), async (request, response) => {
  const reportType = String(request.query.type || "orders");
  const reportQueries = {
    orders: () => request.auth.supabase
      .from("orders")
      .select("order_number,customer_id,status,subtotal,total,currency,created_at")
      .order("created_at", { ascending: false }),
    sales: () => request.auth.supabase
      .from("orders")
      .select("order_number,status,total,currency,created_at")
      .eq("status", "delivered")
      .order("created_at", { ascending: false }),
    consumption: () => request.auth.supabase
      .from("inventory_transactions")
      .select("transaction_type,raw_material_id,order_id,order_item_id,production_task_id,quantity_delta,unit_cost,value_delta,created_at")
      .eq("transaction_type", "order_material_consumption")
      .order("created_at", { ascending: false }),
    wastage: () => request.auth.supabase
      .from("production_wastage")
      .select("order_id,production_task_id,raw_material_id,quantity,reason_code,created_at")
      .order("created_at", { ascending: false }),
    production: () => request.auth.supabase
      .from("production_tasks")
      .select("order_id,order_item_id,assigned_employee_id,quantity,quantity_completed,task_status,due_date,priority")
      .order("due_date", { ascending: true }),
    stock: () => request.auth.supabase
      .from("inventory_balances")
      .select("product_id,raw_material_id,quantity_on_hand,quantity_reserved,average_unit_cost,inventory_value"),
    purchases: () => request.auth.supabase
      .from("purchase_orders")
      .select("po_number,supplier_id,status,ordered_at,expected_at,purchase_order_items(raw_material_id,quantity_ordered,unit_price)")
      .order("ordered_at", { ascending: false })
  };
  const query = reportQueries[reportType];
  if (!query) throw new HttpError(400, "Unsupported report type.");
  const rows = dataOrThrow(await query()) || [];

  if (request.query.format === "csv") {
    response.type("text/csv").attachment(`paperly-${reportType}.csv`).send(toCsv(rows));
    return;
  }
  response.json({ reportType, rows });
});

router.get("/api/v1/admin/:collection", requireAuth, requireRole("admin"), async (request, response, next) => {
  const config = adminLists[request.params.collection];
  if (!config) return next();

  let query = request.auth.supabase
    .from(config.table)
    .select(config.select)
    .limit(500);
  if (config.filter) query = config.filter(query);
  if (request.params.collection === "production-tasks") {
    query = query.order("due_date", { ascending: true });
  } else {
    query = query.order("created_at", { ascending: false });
  }
  response.json(dataOrThrow(await query));
});

router.post("/api/v1/admin/:collection", requireAuth, requireRole("admin"), async (request, response, next) => {
  const fields = adminCreates[request.params.collection];
  if (!fields) return next();
  const input = pickFields(request.body, fields, request.params.collection);
  const row = { ...input };
  if (request.params.collection === "purchase-orders") {
    row.status = "draft";
    row.currency = "PKR";
    row.created_by = request.auth.user.id;
  }
  const table = request.params.collection === "purchase-order-items"
    ? "purchase_order_items"
    : request.params.collection === "purchase-orders"
      ? "purchase_orders"
    : request.params.collection === "raw-materials"
      ? "raw_materials"
      : request.params.collection === "bom"
        ? "bill_of_materials"
        : request.params.collection;
  const result = await request.auth.supabase.from(table).insert(row).select().single();
  response.status(201).json(dataOrThrow(result));
});

router.patch("/api/v1/admin/:collection/:id", requireAuth, requireRole("admin"), async (request, response, next) => {
  const fields = adminUpdates[request.params.collection];
  if (!fields) return next();
  if (!isUuid(request.params.id)) throw new HttpError(400, "Invalid record id.");
  const input = pickFields(request.body, fields, request.params.collection);
  const table = request.params.collection === "raw-materials"
    ? "raw_materials"
    : request.params.collection === "purchase-orders"
      ? "purchase_orders"
    : request.params.collection === "bom"
      ? "bill_of_materials"
      : request.params.collection;
  const result = await request.auth.supabase
    .from(table)
    .update({ ...input, updated_at: new Date().toISOString() })
    .eq("id", request.params.id)
    .select()
    .single();
  response.json(dataOrThrow(result));
});

export default router;
