/// <reference types="vite/client" />

/** Monaco's own URI class, imported directly by tests that need its
 * canonical encoding without loading the whole editor. */
declare module "monaco-editor/base/common/uri.js" {
	export { Uri as URI } from "monaco-editor";
}
