/*
 * The highlighting worker: tokenizes what the page asks (`highlightCore.handle`) off its thread, so
 * that a slow grammar can be stopped by ending the worker.
 */

import { handle, type Reply, type Request } from "./highlightCore";

const scope = self as unknown as {
  onmessage: ((e: MessageEvent<Request>) => void) | null;
  postMessage: (r: Reply) => void;
};

scope.onmessage = (e) => {
  void handle(e.data, (r) => scope.postMessage(r));
};
