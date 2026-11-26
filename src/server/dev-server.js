import "dotenv/config";
import express from "express";
import path from "node:path";
import { fileURLToPath } from "node:url";
import apiApp from "./app.js";

const app = express();
const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const port = Number(process.env.PORT || 3000);

app.disable("x-powered-by");
app.use(express.static(projectRoot, { dotfiles: "deny" }));
app.use(apiApp);

app.listen(port, "127.0.0.1", () => {
  console.log(`Paperly local server listening on http://127.0.0.1:${port}`);
});
