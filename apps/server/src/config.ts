import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { z } from "zod";

const envSchema = z.object({
  HOST: z.string().default("127.0.0.1"),
  PORT: z.coerce.number().int().min(1).max(65535).default(3002),
  MOVIE_ROOT: z.string().min(1),
  DB_PATH: z.string().min(1),
  CACHE_DIR: z.string().min(1),
  /** The ffprobe binary the scan runs. Defaults to "ffprobe" from PATH. */
  FFPROBE_PATH: z.string().min(1).optional(),
  /** The ffmpeg binary the HLS transcode runs. Defaults to "ffmpeg". */
  FFMPEG_PATH: z.string().min(1).optional(),
  LOG_LEVEL: z
    .enum(["fatal", "error", "warn", "info", "debug", "trace", "silent"])
    .default("info"),
});

export type Config = z.infer<typeof envSchema>;

/**
 * Reads the .env of the repository root into the environment, when there
 * is one. The file spares the reader of the repository the three
 * variables in front of every command; the shell still wins, because
 * loadEnvFile never touches a variable that is already set.
 */
function loadDotenvFile(): void {
  // This file sits three directories below the root (apps/server/src).
  const file = fileURLToPath(new URL("../../../.env", import.meta.url));
  if (existsSync(file)) process.loadEnvFile(file);
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  // The file is read for the process environment alone: a caller that
  // hands in an object of its own (the tests do) keeps full control of
  // what the configuration is built from.
  if (env === process.env) loadDotenvFile();
  const parsed = envSchema.safeParse(env);
  if (!parsed.success) {
    const issues = parsed.error.issues
      .map((issue) => `  ${issue.path.join(".") || "(root)"}: ${issue.message}`)
      .join("\n");
    throw new Error(`Invalid configuration:\n${issues}`);
  }
  return parsed.data;
}
