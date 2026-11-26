import {
  createAnonClient,
  createUserClient,
  HttpError,
  throwDatabaseError
} from "./supabase.js";

export async function requireAuth(request, _response, next) {
  try {
    const authorization = request.get("authorization") || "";
    const match = authorization.match(/^Bearer\s+([^\s]+)$/i);

    if (!match) {
      throw new HttpError(401, "Sign in to continue.");
    }

    const accessToken = match[1];
    const { data, error } = await createAnonClient().auth.getUser(accessToken);

    if (error || !data.user) {
      if (error && (!error.status || error.status >= 500)) {
        throw new HttpError(503, "Authentication is temporarily unavailable.");
      }
      throw new HttpError(401, "Your session is invalid or has expired.");
    }

    const supabase = createUserClient(accessToken);
    const profileResult = await supabase
      .from("profiles")
      .select("id, full_name, phone, role, disabled_at")
      .eq("id", data.user.id)
      .maybeSingle();

    if (profileResult.error) throwDatabaseError(profileResult.error);
    if (!profileResult.data || profileResult.data.disabled_at) {
      throw new HttpError(403, "This account is disabled or not provisioned.");
    }

    request.auth = {
      accessToken,
      user: data.user,
      profile: profileResult.data,
      supabase
    };
    return next();
  } catch (error) {
    return next(error);
  }
}

export function requireRole(...roles) {
  return function roleGuard(request, _response, next) {
    if (!request.auth || !roles.includes(request.auth.profile.role)) {
      return next(new HttpError(403, "This account cannot access that workspace."));
    }
    return next();
  };
}
