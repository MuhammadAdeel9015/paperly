import express from "express";
import apiRouter from "./routes.js";
import { HttpError } from "./supabase.js";

const app = express();

app.disable("x-powered-by");
app.use(express.json({ limit: "32kb" }));
app.use(apiRouter);

app.use((_request, response) => {
  response.status(404).json({ error: "Not found" });
});

app.use((error, request, response, next) => {
  if (response.headersSent) return next(error);

  const status = error instanceof HttpError ? error.status : 500;
  const message = error instanceof HttpError
    ? error.message
    : "The request could not be completed.";

  if (status >= 500) {
    console.error("API request failed", {
      method: request.method,
      path: request.path,
      errorName: error?.name || "Error"
    });
  }

  response.status(status).json({ error: message });
});

export default app;
