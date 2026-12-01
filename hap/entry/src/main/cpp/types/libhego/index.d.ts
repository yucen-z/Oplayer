export const olStart: (dataDir: string) => number;
export const olStop: () => number;
export const olRunning: () => number;
export const olVersion: () => string;
export const olPrefetchToken: () => string;
export const olCrashLog: (dataDir: string) => string;

export const olStartAsync: (dataDir: string) => Promise<number>;
export const olStopAsync: () => Promise<number>;
export const olRunningAsync: () => Promise<number>;
export const olVersionAsync: () => Promise<string>;
