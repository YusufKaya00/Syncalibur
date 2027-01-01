import { open } from "node:fs/promises";

export async function read(path) {
  await using file = await open(path);
  using lock = acquire();
  return file.readFile();
}
