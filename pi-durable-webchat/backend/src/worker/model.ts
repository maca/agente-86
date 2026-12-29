import { createModels, createProvider, type Models, type Model, type ProviderStreams } from "@earendil-works/pi-ai";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import { unixFetch } from "./unix-fetch.ts";

export const PROVIDER_ID = "omlx";
export const DEFAULT_CONTEXT_WINDOW = 262_144;
const MAX_OUTPUT_TOKENS = 32_768;
const BASE_URL = "http://localhost/v1";

function positiveInteger(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.floor(value) : undefined;
}

function contextWindowOfEntry(entry: unknown): number | undefined {
  if (typeof entry !== "object" || entry === null || Array.isArray(entry)) return undefined;
  const value = entry as Record<string, unknown>;
  for (const key of ["context_window", "contextWindow", "context_length", "max_context_length", "max_model_len"]) {
    const found = positiveInteger(value[key]);
    if (found !== undefined) return found;
  }
  for (const nested of ["meta", "top_provider", "architecture"]) {
    const inner = value[nested];
    if (typeof inner !== "object" || inner === null) continue;
    const record = inner as Record<string, unknown>;
    for (const key of ["context_window", "context_length", "max_context_length", "max_model_len", "n_ctx", "n_ctx_train"]) {
      const found = positiveInteger(record[key]);
      if (found !== undefined) return found;
    }
  }
  return undefined;
}

export async function fetchContextWindow(socketPath: string, modelId: string): Promise<number> {
  try {
    const response = await unixFetch(socketPath)("http://localhost/v1/models", {
      headers: { accept: "application/json" },
      signal: AbortSignal.timeout(5_000),
    });
    if (!response.ok) return DEFAULT_CONTEXT_WINDOW;
    const body = await response.json() as { data?: unknown };
    const entries = Array.isArray(body.data) ? body.data : [];
    for (const entry of entries) {
      if (typeof entry !== "object" || entry === null) continue;
      if ((entry as Record<string, unknown>).id !== modelId) continue;
      return contextWindowOfEntry(entry) ?? DEFAULT_CONTEXT_WINDOW;
    }
  } catch {
    return DEFAULT_CONTEXT_WINDOW;
  }
  return DEFAULT_CONTEXT_WINDOW;
}

export interface ModelRuntime {
  models: Models;
  model: Model<"openai-completions">;
  contextWindow: number;
}

export function createModelRuntime(input: { socketPath: string; modelId: string; contextWindow: number }): ModelRuntime {
  const maxTokens = Math.min(MAX_OUTPUT_TOKENS, Math.max(1024, Math.floor(input.contextWindow / 4)));
  const model: Model<"openai-completions"> = {
    id: input.modelId,
    name: input.modelId,
    api: "openai-completions",
    provider: PROVIDER_ID,
    baseUrl: BASE_URL,
    reasoning: true,
    input: ["text", "image"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: input.contextWindow,
    maxTokens,
    compat: {
      maxTokensField: "max_tokens",
      supportsDeveloperRole: false,
      thinkingFormat: "qwen",
    },
  };
  const fetchImpl = unixFetch(input.socketPath);
  const completions = openAICompletionsApi();
  const api: ProviderStreams = {
    stream(target, context, options) {
      return completions.stream(target, context, { ...options, fetch: fetchImpl });
    },
    streamSimple(target, context, options) {
      return completions.streamSimple(target, context, { ...options, fetch: fetchImpl });
    },
  };
  const provider = createProvider<"openai-completions">({
    id: PROVIDER_ID,
    name: "model relay",
    baseUrl: BASE_URL,
    auth: {
      apiKey: {
        name: "model relay",
        resolve: async () => ({ auth: { apiKey: "model-relay" } }),
      },
    },
    models: [model],
    api,
  });
  const models = createModels();
  models.setProvider(provider);
  return { models, model, contextWindow: input.contextWindow };
}
