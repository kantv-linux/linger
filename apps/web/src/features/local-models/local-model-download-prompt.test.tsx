import {
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  gemma4E2BDownloadUrl,
  gemma4E2BMirrorDownloadUrl,
  LocalModelDownloadPrompt,
} from "./local-model-download-prompt";
import type { ModelSourceSwitcher } from "./model-source-panel";

const hostInfo = {
  cpu_budget: { ok: true },
  cpu_model: "Test CPU",
  cores: 8,
  gpus: ["card0 test 0000:0000"],
  memory: "16GiB",
};

function fetchJson(body: unknown, ok = true, status = 200) {
  return {
    ok,
    json: async () => body,
    status,
  } as Response;
}

function makeSwitcher(overrides: Partial<ModelSourceSwitcher> = {}) {
  const request = vi.fn();
  return {
    request,
    switcher: {
      clearFeedback: () => undefined,
      failure: undefined,
      pending: undefined,
      request,
      saveRevision: 0,
      ...overrides,
    } satisfies ModelSourceSwitcher,
  };
}

type FetchMock = (input: string, init?: RequestInit) => Promise<Response>;

let fetchSpy: ReturnType<typeof vi.fn<FetchMock>>;

beforeEach(() => {
  fetchSpy = vi.fn<FetchMock>(async (input) => {
    if (input.includes("/api/local-model/host")) return fetchJson(hostInfo);
    throw new Error(`unexpected fetch ${input}`);
  });
  vi.stubGlobal("fetch", fetchSpy);
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  cleanup();
});

describe("LocalModelDownloadPrompt", () => {
  it("offers the Q4_0 weights from both hubs", () => {
    const { switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);

    const download = screen.getByRole("link", {
      name: /^Download from Hugging Face$/u,
    });
    expect(download.getAttribute("href")).toBe(gemma4E2BDownloadUrl);
    expect(download.getAttribute("rel")).toBe("noopener noreferrer");

    const mirror = screen.getByRole("link", { name: /China mirror/u });
    expect(mirror.getAttribute("href")).toBe(gemma4E2BMirrorDownloadUrl);
  });

  it("names the model but no file size, so a different upload is not read as a bug", () => {
    const { switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);
    expect(screen.getAllByText(/gemma4-e2b/u).length).toBeGreaterThan(0);
    expect(screen.queryByText(/4\.8 GB/u)).toBeNull();
  });

  it("replaces the hand-placement steps with one model file entry", () => {
    const { switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);

    expect(
      screen.getByRole("button", { name: /Use this model/u }),
    ).toBeTruthy();
    expect(screen.getByRole("checkbox", { name: /GPU/u })).toBeTruthy();
    // The old copy told the user to drop a file in llm/ and hand-fill BYOK.
    expect(screen.queryByText(/llm\//u)).toBeNull();
    expect(screen.queryByText(/LINGER_LLAMA_MODEL/u)).toBeNull();
    expect(screen.queryByText(/127\.0\.0\.1:8125/u)).toBeNull();
  });

  it("shows the current model and offers Switch when one is already served", async () => {
    fetchSpy.mockImplementation(async (input) => {
      if (input.includes("/api/local-model/host"))
        return fetchJson({
          ...hostInfo,
          recorded_model: "current-model.gguf",
          recorded_model_available: true,
        });
      throw new Error(`unexpected fetch ${input}`);
    });
    const { switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);

    expect(
      await screen.findByText(
        /current-model\.gguf is running on this computer/u,
      ),
    ).toBeTruthy();
    expect(screen.getByRole("button", { name: /Switch/u })).toBeTruthy();
  });

  it("lights the button only for a .gguf path", async () => {
    const { request, switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);
    const button = screen.getByRole("button", { name: /Use this model/u });
    const input = screen.getByRole("textbox");

    fireEvent.change(input, {
      target: { value: "/home/you/models/notes.txt" },
    });
    expect(button).toBeDisabled();
    expect(screen.getByText(/absolute path to a \.gguf/u)).toBeTruthy();
    fireEvent.click(button);
    expect(request).not.toHaveBeenCalled();

    fireEvent.change(input, {
      target: { value: "/home/you/models/your-model.gguf" },
    });
    await waitFor(() => expect(button).not.toBeDisabled());
    expect(screen.queryByText(/absolute path to a \.gguf/u)).toBeNull();
  });

  it("starts the server and wires the model source in one step", async () => {
    const { request, switcher } = makeSwitcher();
    const modelSource = {
      byok: {
        base_url: "http://127.0.0.1:8125",
        context_window: 16384,
        endpoint: "/chat/completions",
        model_id: "your-model",
        path: "/v1",
        protocol: "openai-chat",
      },
      mode: "byok",
      runtime: "pi",
    };
    fetchSpy.mockImplementation(async (input, init) => {
      if (input.includes("/api/local-model/host")) return fetchJson(hostInfo);
      if (input.includes("/api/local-model/serve")) {
        expect(init?.method).toBe("POST");
        expect(
          typeof init?.body === "string" ? JSON.parse(init.body) : init?.body,
        ).toEqual({
          enable_gpu: false,
          gguf_path: "/home/you/models/your-model.gguf",
        });
        return fetchJson({
          ok: true,
          model_id: "your-model",
          model_source: modelSource,
        });
      }
      throw new Error(`unexpected fetch ${input}`);
    });

    render(<LocalModelDownloadPrompt switcher={switcher} />);
    fireEvent.change(screen.getByRole("textbox"), {
      target: { value: "/home/you/models/your-model.gguf" },
    });
    fireEvent.click(screen.getByRole("button", { name: /Use this model/u }));

    await waitFor(() => expect(request).toHaveBeenCalledTimes(1));
    expect(request).toHaveBeenCalledWith(modelSource);
    expect(
      await screen.findByText(/your-model is running on this computer/u),
    ).toBeTruthy();
  });

  it("filters a machine too slow for CPU inference until GPU is on", async () => {
    fetchSpy.mockImplementation(async () =>
      fetchJson({
        ...hostInfo,
        cpu_budget: { ok: false, reason: "memory 4GiB is below 8GiB" },
      }),
    );
    const { request, switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);

    fireEvent.change(screen.getByRole("textbox"), {
      target: { value: "/home/you/models/your-model.gguf" },
    });
    const button = screen.getByRole("button", { name: /Use this model/u });
    await waitFor(() => expect(button).toBeDisabled());
    expect(screen.getByText(/memory 4GiB is below 8GiB/u)).toBeTruthy();
    fireEvent.click(button);
    expect(request).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole("checkbox", { name: /GPU/u }));
    await waitFor(() => expect(button).not.toBeDisabled());
    expect(screen.queryByText(/memory 4GiB is below 8GiB/u)).toBeNull();
  });

  it("surfaces a server-side start failure as one readable line", async () => {
    fetchSpy.mockImplementation(async (input) => {
      if (input.includes("/api/local-model/host")) return fetchJson(hostInfo);
      return fetchJson(
        {
          error:
            "Vulkan backend initialization failed (GPU unavailable or out of device memory); turn GPU off and try again",
          ok: false,
        },
        false,
        500,
      );
    });
    const { request, switcher } = makeSwitcher();
    render(<LocalModelDownloadPrompt switcher={switcher} />);
    fireEvent.change(screen.getByRole("textbox"), {
      target: { value: "/home/you/models/your-model.gguf" },
    });
    fireEvent.click(screen.getByRole("button", { name: /Use this model/u }));

    expect(
      await screen.findByText(/Vulkan backend initialization failed/u),
    ).toBeTruthy();
    expect(request).not.toHaveBeenCalled();
  });
});
