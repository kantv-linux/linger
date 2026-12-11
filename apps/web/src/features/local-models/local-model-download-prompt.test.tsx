import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";

import {
  gemma4E2BDownloadUrl,
  gemma4E2BMirrorDownloadUrl,
  LocalModelDownloadPrompt,
} from "./local-model-download-prompt";

afterEach(cleanup);

describe("LocalModelDownloadPrompt", () => {
  it("offers the Q4_0 weights from both hubs and says where they go", () => {
    render(<LocalModelDownloadPrompt />);

    const download = screen.getByRole("link", {
      name: /Hugging Face/u,
    });
    expect(download.getAttribute("href")).toBe(gemma4E2BDownloadUrl);
    expect(download.getAttribute("rel")).toBe("noopener noreferrer");

    const mirror = screen.getByRole("link", { name: /China mirror/u });
    expect(mirror.getAttribute("href")).toBe(gemma4E2BMirrorDownloadUrl);

    // The launcher's model dir and the loopback server the BYOK form fills in.
    expect(screen.getByText(/llm\//u)).toBeTruthy();
    expect(screen.getByText(/LINGER_LLAMA_MODEL/u)).toBeTruthy();
    expect(screen.getByText(/127\.0\.0\.1:8125/u)).toBeTruthy();
  });

  it("names the model and its size so a first run knows what to fetch", () => {
    render(<LocalModelDownloadPrompt />);
    expect(screen.getAllByText(/gemma4-e2b/u).length).toBeGreaterThan(0);
    expect(screen.getByText(/4\.8 GB/u)).toBeTruthy();
  });
});
