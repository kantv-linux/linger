export declare const DEFAULT_LLM_PORT: number;
export declare const HEALTH_TIMEOUT_MS: number;
export declare const MIN_CPU_INFERENCE_MEM_BYTES: number;
export declare const MIN_CPU_INFERENCE_CORES: number;

export interface HostInfo {
  cpuModel: string;
  cores: number;
  flags: string[];
  memTotalBytes: number;
  gpus: string[];
}

export declare function serverArgs(
  model: string,
  port: number,
  options?: { enableGpu?: boolean; alias?: string },
): string[];
export declare function readHostInfo(): HostInfo;
export declare function cpuInferenceBudget(
  info: HostInfo,
): { ok: true } | { ok: false; reason: string };
export declare function formatHostInfo(info: HostInfo): string;
export declare function formatBytes(bytes: number): string;
export declare function describeServerFailure(options: {
  logPath?: string;
  signalCode: NodeJS.Signals | null;
  exitCode: number | null;
}): string;
export declare function modelAlias(modelPath: string): string;
export declare function statePaths(stateDir: string): {
  logPath: string;
  pidPath: string;
  argvPath: string;
  statePath: string;
};
export declare function resolveStateDir(env?: NodeJS.ProcessEnv): string;
export declare function recordedModel(
  stateDir: string,
): { modelPath: string; enableGpu: boolean } | undefined;
export declare function resolveLaunchModel(
  stateDir: string,
  env?: NodeJS.ProcessEnv,
): string | undefined;
export declare function llamaServerBinary(env?: NodeJS.ProcessEnv): string;
export declare function isHealthy(origin: string): Promise<boolean>;
export declare function readServedModel(
  origin: string,
): Promise<
  | { contextWindow: number | undefined; modelPath: string | undefined }
  | undefined
>;
export declare function readServedContext(
  origin: string,
): Promise<number | undefined>;
export declare function ensureLocalModelServer(options: {
  modelPath: string;
  enableGpu?: boolean;
  env?: NodeJS.ProcessEnv;
  replace?: boolean;
  stateDir: string;
  port?: number;
}): Promise<{
  alias: string;
  baseUrl: string;
  contextWindow: number | undefined;
  modelPath: string;
  port: number;
  reused: boolean;
}>;
export declare function runEnsureCli(
  argv?: string[],
  env?: NodeJS.ProcessEnv,
): Promise<number>;
