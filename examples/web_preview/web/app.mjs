import { startApp } from "./nb/js/nb_web_host.mjs";
import { connectHttpGroup } from "./nb/http_client.mjs";

export async function startPreview(canvas, mirror, wasmURL, apiOrigin = location.origin) {
  let http = null;
  let hostContext = null;
  const handle = await startApp(canvas, mirror, wasmURL, {
    initArgs: [apiOrigin],
    debugGlobal: "__obWebPreview",
    setup(context) {
      hostContext = context;
      return {
        beforeStep() {
          // `setup` runs before WebAssembly.instantiate; bind `connectHttpGroup`
          // lazily on the first `beforeStep` once exports are live.
          if (!http && context.exports) {
            http = connectHttpGroup(context, 4);
          }
          http?.beforeStep();
        },
        debug: {
          state: () => JSON.parse(context.exports.nb_preview_state_json()),
          setTitle(title) {
            const ok = context.exports.nb_preview_set_title(title);
            if (ok) context.wake();
            return ok;
          },
          action(name) {
            const ok = context.exports.nb_preview_action(name);
            if (ok) context.wake();
            return ok;
          },
          disposeHttp() {
            http?.dispose();
          },
        },
      };
    },
  });
  window.addEventListener("pagehide", () => {
    http?.dispose();
    handle.dispose();
  }, { once: true });
  return { handle, http, context: hostContext };
}

try {
  await startPreview(
    document.querySelector("#app"),
    document.querySelector("#mirror"),
    new URL("./web_preview.wasm", import.meta.url),
    location.origin,
  );
} catch (error) {
  const output = document.querySelector("#failure");
  output.hidden = false;
  output.textContent = "Preview failed to start: " + (error?.message ?? String(error));
  throw error;
}
