import { afterEach, describe, expect, it } from "vitest";

import { resetLanguageForTest, translate } from "@/i18n/language";

import { activeSourceLabel } from "./model-source-panel";
import type { ModelSourceStatus } from "./model-source-queries";

function byokStatus(base_url: string, model_id: string): ModelSourceStatus {
  return {
    byok: {
      base_url,
      configured: true,
      endpoint: "/chat/completions",
      key_saved: true,
      model_id,
      path: "/v1",
      protocol: "openai-chat",
    },
    mode: "byok",
    runtime: "pi",
    runtime_model: model_id,
  };
}

afterEach(() => {
  resetLanguageForTest();
});

describe("activeSourceLabel", () => {
  it("calls a model the Computer serves on its own loopback BYOM", () => {
    expect(
      activeSourceLabel(
        byokStatus("http://127.0.0.1:8125", "gemma-4-E4B_q4_0-it.gguf"),
        translate,
      ),
    ).toBe("BYOM gemma-4-E4B_q4_0-it.gguf");
    expect(
      activeSourceLabel(
        byokStatus("http://localhost:8125", "my-model.gguf"),
        translate,
      ),
    ).toBe("BYOM my-model.gguf");
  });

  it("calls an endpoint the user brings a key to BYOK", () => {
    expect(
      activeSourceLabel(
        byokStatus("https://api.example.com", "vendor/model"),
        translate,
      ),
    ).toBe("BYOK vendor/model");
    // A LAN box is somebody's server, not this Computer's own model file.
    expect(
      activeSourceLabel(
        byokStatus("http://192.168.1.5:8080", "their-model"),
        translate,
      ),
    ).toBe("BYOK their-model");
  });
});
