import { createClient } from "@supabase/supabase-js";

export class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function getPublicSettings() {
  const url = process.env.SUPABASE_URL;
  const anonKey = process.env.SUPABASE_ANON_KEY;

  if (!url || !anonKey) {
    throw new HttpError(503, "Supabase is not configured on the server.");
  }

  return { url, anonKey };
}

const authOptions = {
  auth: {
    autoRefreshToken: false,
    persistSession: false,
    detectSessionInUrl: false
  }
};

export function getPublicSupabaseConfig() {
  const { url, anonKey } = getPublicSettings();
  return { url, anonKey };
}

export function createAnonClient() {
  const { url, anonKey } = getPublicSettings();
  return createClient(url, anonKey, authOptions);
}

export function createUserClient(accessToken) {
  const { url, anonKey } = getPublicSettings();
  return createClient(url, anonKey, {
    ...authOptions,
    global: {
      headers: { Authorization: `Bearer ${accessToken}` }
    }
  });
}

export function createServiceClient() {
  const { url } = getPublicSettings();
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;

  if (!serviceRoleKey) {
    throw new HttpError(503, "This administrative operation is not configured.");
  }

  return createClient(url, serviceRoleKey, authOptions);
}

export function throwDatabaseError(error) {
  if (!error) return;

  if (error.code === "23505" || error.code === "23514" || error.code === "23503") {
    throw new HttpError(409, "The request conflicts with current business data.");
  }

  if (error.status === 401 || error.status === 403) {
    throw new HttpError(error.status, "This account is not authorized for that action.");
  }

  if (error.status && error.status >= 500) {
    throw new HttpError(503, "The database service is temporarily unavailable.");
  }

  throw new HttpError(400, "The database rejected the request.");
}
