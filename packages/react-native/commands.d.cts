interface ReactNativeCommand {
  name: string;
  description: string;
  options: Array<{
    name: string;
    description: string;
    parse?: (value: string, previous?: string[]) => unknown;
    default?: string | boolean;
  }>;
  func: (argv: string[], config: { root: string }, args: Record<string, unknown>) => Promise<void>;
}

/** `bundle` and `start` for the `commands` of react-native.config.js. */
declare const commands: ReactNativeCommand[];
export = commands;
