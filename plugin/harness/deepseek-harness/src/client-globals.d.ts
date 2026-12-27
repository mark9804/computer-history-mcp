/**
 * Runtime helper supplied by the DSH Client module loader to a client script's
 * factory. Only React is requested by this plugin.
 */
declare function require(id: string): unknown;

interface Window {
  __ModuleLoader__: {
    load(definition: {
      readonly id: string;
      factory(require: (id: string) => unknown): unknown;
    }): void;
  };
}
