import fs from "node:fs";
export const data = await fs.promises.readFile(new URL("./a", import.meta.url));
export default class { #secret = 1; static { this.x = 1_000; } }
