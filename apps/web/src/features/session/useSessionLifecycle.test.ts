// @vitest-environment jsdom
import { afterEach, expect, test, vi } from "vitest";
import { act, cleanup, renderHook } from "@testing-library/react";
import { isDependencyName, type CreateSessionResponse, type Dependency, type Language } from "@atomis/protocol";
import { recoveryDependencies, useSessionLifecycle } from "./useSessionLifecycle.js";
import { WorkspaceGoneError } from "../runtime/useRuntimeSocket.js";
import type { Settings } from "../../shared/stores/settings.js";
import { loadActiveWorkspace, saveActiveWorkspace } from "../../shared/stores/workspaces.js";

afterEach(() => { cleanup(); vi.unstubAllGlobals(); localStorage.clear(); });

function mount(persistent = false, scratch?: { input: string; dependencies: Dependency[] }) {
  const old = { sessionId: "old", authToken: "old-token", language: "py", documentUri: "file:///old/main.py", initialSource: "original",
    ...(persistent ? {workspace: {id: "original-workspace", name: "My work"}} : {}),
  } as CreateSessionResponse;
  const filesRef = {current: [
    {path: "main.py", uri: "file:///old/main.py", source: "local edits"},
    {path: "lib/helper.py", uri: "file:///old/lib/helper.py", source: "helper edits"},
    {path: "input.txt", uri: "file:///old/input.txt", source: "my data"},
  ]};
  const sessionRef = {current: old as CreateSessionResponse | undefined};
  const options = {sessionRef, filesRef, setSession: vi.fn(), entryRef: {current:"main.py"},
    activeLanguageRef:{current:"py" as Language}, versionRef:{current:9}, settingsRef:{current:{} as Settings},
    lspClientsRef:{current:{}}, setProjectFiles: vi.fn(), setSettings: vi.fn(),setStartupError:vi.fn(),
    onSwitchFailed:vi.fn(),setSwitching:vi.fn(),setCapabilities:vi.fn(),setStatus:vi.fn(),setPeek:vi.fn(),
    resetToEntry:vi.fn(),closeRuntime:vi.fn(),resetRuntime:vi.fn(),closePicker:vi.fn(),
    ...(scratch ? { scratchStateRef: { current: scratch } } : {}),
  };
  const rendered=renderHook(()=>useSessionLifecycle(options));
  return {rendered, options, old};
}

test("scratch recovery restores every file and resets the runtime version", async()=>{
  const {rendered, options}=mount();
  const created={sessionId:"new",language:"py",files:options.filesRef.current,initialSource:"local edits",documentUri:"file:///new/main.py"};
  const fetch=vi.fn().mockResolvedValue({ok:true,json:()=>Promise.resolve(created)});vi.stubGlobal("fetch",fetch);
  await act(()=>rendered.result.current.recoverSession(["main.py"]));
  const body=JSON.parse(fetch.mock.calls[0]?.[1].body ?? "{}");
  expect(body.files.map((file: {path:string})=>file.path)).toEqual(["main.py","lib/helper.py","input.txt"]);
  expect(body.files[0].source).toBe("local edits");
  expect(options.setProjectFiles).toHaveBeenCalledWith(created.files);
  expect(options.versionRef.current).toBe(1);
});

test("dirty persistent recovery reopens the same workspace and keeps the unsaved files on screen",async()=>{
  const {rendered, options}=mount(true);
  const served=[
    {path:"main.py",uri:"file:///new/main.py",source:"server copy"},
    {path:"lib/helper.py",uri:"file:///new/lib/helper.py",source:"server helper"},
    {path:"gone.py",uri:"file:///new/gone.py",source:"deleted locally"},
  ];
  const created={sessionId:"new",language:"py",documentUri:"file:///new/main.py",files:served,workspace:{id:"original-workspace"}};
  const fetch=vi.fn().mockResolvedValue({ok:true,json:()=>Promise.resolve(created)});vi.stubGlobal("fetch",fetch);
  await act(()=>rendered.result.current.recoverSession(["main.py","gone.py","input.txt"]));
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(JSON.parse(fetch.mock.calls[0]?.[1].body)).toEqual({language:"py",workspace:"original-workspace",continues:{sessionId:"old",authToken:"old-token"}});
  expect(options.setProjectFiles).toHaveBeenCalledWith([
    {path:"lib/helper.py",uri:"file:///new/lib/helper.py",source:"server helper"},
    {path:"main.py",uri:"file:///new/main.py",source:"local edits"},
    {path:"input.txt",uri:"file:///new/input.txt",source:"my data"},
  ]);
});

test("a clean persistent session reopens the existing workspace",async()=>{
  const {rendered, options}=mount(true);
  const fetch=vi.fn().mockResolvedValue({ok:true,json:()=>Promise.resolve({sessionId:"new",language:"py",files:options.filesRef.current})});
  vi.stubGlobal("fetch",fetch);
  await act(()=>rendered.result.current.recoverSession([]));
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(JSON.parse(fetch.mock.calls[0]?.[1].body)).toEqual({language:"py",workspace:"original-workspace",continues:{sessionId:"old",authToken:"old-token"}});
});

test("a failed recovery preserves the local files and old session for retry",async()=>{
  const {rendered, options, old}=mount();
  vi.stubGlobal("fetch",vi.fn().mockResolvedValue({ok:false,status:503}));
  await act(async()=>{await expect(rendered.result.current.recoverSession(["main.py"])).rejects.toThrow("503")});
  expect(options.sessionRef.current).toBe(old);
  expect(options.setProjectFiles).not.toHaveBeenCalled();
  expect(options.closeRuntime).not.toHaveBeenCalled();
  expect(options.setSwitching).toHaveBeenLastCalledWith(false);
});

test("a recovery refused because the workspace is gone says so", async()=>{
  const {rendered, options, old}=mount(true);
  vi.stubGlobal("fetch",vi.fn().mockResolvedValue({ok:false,status:404,json:()=>Promise.resolve({error:"Unknown workspace"})}));
  // Pre-fix a plain "Session recovery failed (404)", retried forever.
  await act(async()=>{await expect(rendered.result.current.recoverSession(["main.py"])).rejects.toBeInstanceOf(WorkspaceGoneError)});
  expect(options.sessionRef.current).toBe(old);
  expect(options.closeRuntime).not.toHaveBeenCalled();
});

test("scratch recovery carries the Input and the dependencies the session had", async()=>{
  const deps = Array.from({length: 20}, (_, i) => ({name: `pkg${i}`, version: ""}));
  const {rendered, options}=mount(false, {input: "3 4\n", dependencies: [{name: "requests", version: "==2.32.5"}, ...deps]});
  const created={sessionId:"new",language:"py",files:options.filesRef.current,initialSource:"local edits",documentUri:"file:///new/main.py"};
  const fetch=vi.fn().mockResolvedValue({ok:true,json:()=>Promise.resolve(created)});vi.stubGlobal("fetch",fetch);
  await act(()=>rendered.result.current.recoverSession([]));
  const body=JSON.parse(fetch.mock.calls[0]?.[1].body ?? "{}");
  expect(body.input).toBe("3 4\n");
  // The server refuses more than 16, and the whole request with them.
  expect(body.dependencies).toHaveLength(16);
  expect(body.dependencies[0]).toBe("requests==2.32.5");
});

test("recovered dependencies keep their versions and never fail the request", ()=>{
  expect(recoveryDependencies("go", [{name: "github.com/google/uuid", version: "v1.3.0"}]))
    .toEqual(["github.com/google/uuid@v1.3.0"]);
  expect(recoveryDependencies("ts", [{name: "@types/node", version: "^22.0.0"}, {name: "zod", version: ""}]))
    .toEqual(["@types/node@^22.0.0", "zod"]);
  expect(recoveryDependencies("rust", [{name: "serde", version: "1.0"}])).toEqual(["serde@1.0"]);
  // A range is a name uv takes as it is; a marker the catalog left in the
  // name is dropped instead of refusing the recovery.
  expect(recoveryDependencies("py", [{name: "requests", version: ">=2.32.5"}, {name: "colorama;", version: ""}]))
    .toEqual(["requests>=2.32.5"]);
  expect(recoveryDependencies("py", [{name: "fastapi", version: "[standard]>=0.115,<1"}]))
    .toEqual(["fastapi[standard]>=0.115,<1"]);
  // Not a version a command line should see: the bare name.
  expect(recoveryDependencies("ts", [{name: "zod", version: "$(boom)"}])).toEqual(["zod"]);
  expect(recoveryDependencies("zig", [{name: "https://example.com/x.tar.gz", version: "0.1.0"}]))
    .toEqual(["https://example.com/x.tar.gz"]);
});

test("a persistent workspace keeps its own Input and manifest", async()=>{
  const {rendered, options}=mount(true, {input: "typed", dependencies: [{name: "requests", version: ""}]});
  const fetch=vi.fn().mockResolvedValue({ok:true,json:()=>Promise.resolve({sessionId:"new",language:"py",files:options.filesRef.current})});
  vi.stubGlobal("fetch",fetch);
  await act(()=>rendered.result.current.recoverSession([]));
  expect(JSON.parse(fetch.mock.calls[0]?.[1].body)).toEqual({language:"py",workspace:"original-workspace",continues:{sessionId:"old",authToken:"old-token"}});
});

const unknownWorkspace = {ok:false,status:500,json:()=>Promise.resolve({error:"Unknown workspace"})};
const serverDown = {ok:false,status:503,json:()=>Promise.reject(new SyntaxError("not JSON"))};

test("a boot that fails for another reason keeps the stored workspace", async()=>{
  const {rendered, options}=mount();
  options.sessionRef.current = undefined;
  saveActiveWorkspace("my-work");
  const fetch=vi.fn().mockResolvedValue(serverDown);vi.stubGlobal("fetch",fetch);
  act(()=>{rendered.result.current.boot();});
  await vi.waitFor(()=>expect(options.setStartupError).toHaveBeenCalledWith("Session creation failed (503)"));
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(loadActiveWorkspace()).toBe("my-work");
  expect(options.setSession).not.toHaveBeenCalled();
});

const deleting = {ok:false,status:503,json:()=>Promise.resolve({error:"This workspace is being deleted"})};

test("a boot while its workspace is being deleted waits to see how that ends", async()=>{
  vi.useFakeTimers();
  try {
    const {rendered, options}=mount();
    options.sessionRef.current = undefined;
    saveActiveWorkspace("my-work");
    const created={sessionId:"new",language:"py",documentUri:"file:///new/main.py",initialSource:"",workspace:{id:"my-work",name:"W"}};
    // The deletion failed: the workspace is still there.
    const fetch=vi.fn().mockResolvedValueOnce(deleting).mockResolvedValueOnce(deleting).mockResolvedValueOnce({ok:true,json:()=>Promise.resolve(created)});
    vi.stubGlobal("fetch",fetch);
    act(()=>{rendered.result.current.boot();});
    await act(()=>vi.advanceTimersByTimeAsync(2500));
    // Pre-fix the first answer was a 404 and the boot forgot the workspace.
    expect(options.setSession).toHaveBeenCalledWith(created);
    expect(fetch).toHaveBeenCalledTimes(3);
    for (const call of fetch.mock.calls) expect(JSON.parse(call[1].body).workspace).toBe("my-work");
    expect(loadActiveWorkspace()).toBe("my-work");
    expect(options.setStartupError).not.toHaveBeenCalled();
  } finally { vi.useRealTimers(); }
});

test("a boot into a workspace that is gone forgets it and opens scratch", async()=>{
  const {rendered, options}=mount();
  options.sessionRef.current = undefined;
  saveActiveWorkspace("deleted");
  const created={sessionId:"new",language:"py",documentUri:"file:///new/main.py",initialSource:""};
  const fetch=vi.fn().mockResolvedValueOnce(unknownWorkspace).mockResolvedValueOnce({ok:true,json:()=>Promise.resolve(created)});
  vi.stubGlobal("fetch",fetch);
  act(()=>{rendered.result.current.boot();});
  await vi.waitFor(()=>expect(options.setSession).toHaveBeenCalledWith(created));
  expect(JSON.parse(fetch.mock.calls[1]?.[1].body).workspace).toBeUndefined();
  expect(loadActiveWorkspace()).toBeUndefined();
});

test("a failed switch reports it instead of opening scratch", async()=>{
  const {rendered, options}=mount();
  const fetch=vi.fn().mockResolvedValue(unknownWorkspace);vi.stubGlobal("fetch",fetch);
  act(()=>{rendered.result.current.switchToWorkspace("deleted");});
  await vi.waitFor(()=>expect(options.onSwitchFailed).toHaveBeenCalledWith("Session creation failed (500): Unknown workspace"));
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(options.setSession).not.toHaveBeenCalled();
  expect(loadActiveWorkspace()).toBeUndefined();
});

test("a switch that fails for another reason keeps the workspace to retry", async()=>{
  const {rendered, options}=mount();
  const fetch=vi.fn().mockResolvedValue(serverDown);vi.stubGlobal("fetch",fetch);
  act(()=>{rendered.result.current.switchToWorkspace("my-work");});
  await vi.waitFor(()=>expect(options.onSwitchFailed).toHaveBeenCalledWith("Session creation failed (503)"));
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(loadActiveWorkspace()).toBe("my-work");
});

test("a stale failure never clears the workspace a newer switch opened", async()=>{
  const {rendered, options}=mount();
  let readBody: ((body: {error: string}) => void) | undefined;
  const goneLater = {ok:false,status:404,json:()=>new Promise<{error: string}>((resolve)=>{readBody=resolve;})};
  const created={sessionId:"new",language:"py",documentUri:"file:///new/main.py",initialSource:"",workspace:{id:"b",name:"B"}};
  const fetch=vi.fn().mockResolvedValueOnce(goneLater).mockResolvedValueOnce({ok:true,json:()=>Promise.resolve(created)});
  vi.stubGlobal("fetch",fetch);
  act(()=>{rendered.result.current.switchToWorkspace("deleted");});
  await vi.waitFor(()=>expect(fetch).toHaveBeenCalledTimes(1));
  act(()=>{rendered.result.current.switchToWorkspace("b");});
  await vi.waitFor(()=>expect(options.setSession).toHaveBeenCalledWith(created));
  await act(async()=>{readBody?.({error:"Unknown workspace"}); await Promise.resolve();});
  expect(loadActiveWorkspace()).toBe("b");
  expect(options.onSwitchFailed).not.toHaveBeenCalled();
  expect(fetch).toHaveBeenCalledTimes(2);
});

test("the client takes the dependency names the server does (protocol.rs DependencyName)", ()=>{
  for (const name of ["requests>=2.31", "fastapi[standard]>=0.115,<1", "serde@1.0", "@types/node@^22"])
    expect(isDependencyName(name)).toBe(true);
  for (const name of ["-x", "a b", "x;y", "$(x)", "a\u0007b", ""])
    expect(isDependencyName(name)).toBe(false);
});
