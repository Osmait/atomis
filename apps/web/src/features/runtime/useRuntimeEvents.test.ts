// @vitest-environment jsdom
import { afterEach, expect, test, vi } from "vitest";
import { act, cleanup, renderHook } from "@testing-library/react";
import { useRuntimeEvents } from "./useRuntimeEvents.js";

afterEach(cleanup);

test("a queued older peer edit cannot roll back a newer catalog revision", () => {
  const setProjectFiles=vi.fn();
  const options={versionRef:{current:7},filesRef:{current:[]},setProjectFiles,
    monacoRef:{current:undefined},entryRef:{current:"main.py"},pinnedLogLocationRef:{current:undefined},
    logSourceDecorationsRef:{current:undefined},setStatus:vi.fn()};
  const {result}=renderHook(()=>useRuntimeEvents(options));
  const apply=vi.fn(() => true);
  result.current.applyRemoteEditRef.current=apply;
  const files=[{path:"main.py",uri:"file:///main.py",source:"newest"}];
  act(()=>result.current.handleRuntimeEvent({type:"project.changed",revision:5,files}));
  act(()=>result.current.handleRuntimeEvent({type:"document.changed",revision:4,path:"main.py",source:"older"}));
  act(()=>result.current.handleRuntimeEvent({type:"project.changed",revision:3,files:[]}));
  expect(result.current.revisionRef.current).toBe(5);
  expect(apply).not.toHaveBeenCalled();
  expect(setProjectFiles).toHaveBeenCalledTimes(1);
  expect(setProjectFiles).toHaveBeenCalledWith(files);
});

test("the inline-values truncation notice is cleared when the next run starts", () => {
  const options={versionRef:{current:1},filesRef:{current:[]},setProjectFiles:vi.fn(),
    monacoRef:{current:undefined},entryRef:{current:"main.py"},pinnedLogLocationRef:{current:undefined},
    logSourceDecorationsRef:{current:undefined},setStatus:vi.fn()};
  const {result}=renderHook(()=>useRuntimeEvents(options));
  const notice={message:"Inline values truncated",severity:"information" as const,line:1,column:1,source:"probes"};
  act(()=>result.current.handleRuntimeEvent({type:"diagnostics",documentVersion:1,owner:"probes",diagnostics:[notice]}));
  expect(result.current.diagnostics.probes).toEqual([notice]);
  act(()=>result.current.handleRuntimeEvent({type:"run.state",documentVersion:1,runId:"r",state:"instrumenting"}));
  expect(result.current.diagnostics.probes).toEqual([]);
});

function mountRuntime() {
  let renders=0;
  const options={versionRef:{current:1},filesRef:{current:[]},setProjectFiles:vi.fn(),
    monacoRef:{current:undefined},entryRef:{current:"main.py"},pinnedLogLocationRef:{current:undefined},
    logSourceDecorationsRef:{current:undefined},setStatus:vi.fn()};
  const rendered=renderHook(()=>{renders+=1;return useRuntimeEvents(options);});
  return {result:rendered.result,renders:()=>renders};
}

/** Frames run when the test says so. */
function stubFrames() {
  const frames=new Map<number,FrameRequestCallback>();
  let next=0;
  vi.stubGlobal("requestAnimationFrame",(callback:FrameRequestCallback)=>{frames.set(++next,callback);return next;});
  vi.stubGlobal("cancelAnimationFrame",(id:number)=>{frames.delete(id);});
  return {
    pending:()=>frames.size,
    run:()=>{const due=[...frames.values()];frames.clear();for(const callback of due)callback(0);},
  };
}

const outputEvent=(chunk:string)=>({type:"output",documentVersion:1,runId:"r",stream:"stdout",category:"program",chunk}) as never;

afterEach(()=>vi.unstubAllGlobals());

test("output arriving message by message renders once a frame, in order", () => {
  const frames=stubFrames();
  const {result,renders}=mountRuntime();
  const before=renders();
  // One websocket message each, as a program printing in a loop sends them.
  for(let line=0;line<50;line+=1)
    act(()=>result.current.handleRuntimeEvent(outputEvent(`line ${line}\n`)));
  // Every message used to render the app.
  expect(renders()).toBe(before);
  expect(frames.pending()).toBe(1);
  act(()=>frames.run());
  expect(renders()).toBe(before+1);
  expect(result.current.output.map((entry)=>entry.chunk)).toEqual(
    Array.from({length:50},(_,line)=>`line ${line}\n`));
  expect(result.current.output.map((entry)=>entry.seq)).toEqual(
    Array.from({length:50},(_,line)=>line+1));
});

test("a change to the output takes what is queued first", () => {
  const frames=stubFrames();
  const {result}=mountRuntime();
  act(()=>result.current.handleRuntimeEvent(outputEvent("old run\n")));
  // The next run starts: its clear came after the old line, so it wins.
  act(()=>result.current.handleRuntimeEvent({type:"run.state",documentVersion:1,runId:"r2",state:"instrumenting"} as never));
  act(()=>frames.run());
  expect(result.current.output).toEqual([]);
  // Typed input lands after the program's line that preceded it.
  act(()=>result.current.handleRuntimeEvent(outputEvent("Name? ")));
  act(()=>result.current.echoInput("Ada\n"));
  expect(result.current.output.map((entry)=>entry.chunk)).toEqual(["Name? ","Ada\n"]);
  expect(frames.pending()).toBe(0);
  // The run ends right after its last line: the line is there with it.
  act(()=>result.current.handleRuntimeEvent(outputEvent("bye\n")));
  act(()=>result.current.handleRuntimeEvent({type:"run.state",documentVersion:1,runId:"r2",state:"succeeded"} as never));
  expect(result.current.runState).toBe("succeeded");
  expect(result.current.output.at(-1)?.chunk).toBe("bye\n");
});

test("a refused file operation's catalog applies whatever version the editor is at", () => {
  const setProjectFiles=vi.fn();
  const options={versionRef:{current:9},filesRef:{current:[]},setProjectFiles,
    monacoRef:{current:undefined},entryRef:{current:"main.py"},pinnedLogLocationRef:{current:undefined},
    logSourceDecorationsRef:{current:undefined},setStatus:vi.fn()};
  const {result}=renderHook(()=>useRuntimeEvents(options));
  const files=[{path:"main.py",uri:"file:///main.py",source:"server"}];
  // Refused at version 3; the user has typed on to 9 since.
  act(()=>result.current.handleRuntimeEvent({type:"document.refused",documentVersion:3,files}));
  // A plain refusal (an edit's) carries nothing to apply.
  act(()=>result.current.handleRuntimeEvent({type:"document.refused",documentVersion:4}));
  expect(setProjectFiles).toHaveBeenCalledTimes(1);
  expect(setProjectFiles).toHaveBeenCalledWith(files);
});

test("the inline-values truncation notice comes after the output that preceded it", () => {
  stubFrames();
  const {result}=mountRuntime();
  act(()=>result.current.handleRuntimeEvent(outputEvent("before the cap\n")));
  const notice={message:"Inline values truncated",severity:"information" as const,line:1,column:1,source:"probes"};
  act(()=>result.current.handleRuntimeEvent({type:"diagnostics",documentVersion:1,owner:"probes",diagnostics:[notice]}));
  // No frame has run: the notice took the queued line with it.
  expect(result.current.output.map((entry)=>entry.chunk)).toEqual(["before the cap\n"]);
  expect(result.current.diagnostics.probes).toEqual([notice]);
});

test("peer edits in one render are each applied in order", () => {
  const {result} = mountRuntime();
  const apply = vi.fn(() => true);
  result.current.applyRemoteEditRef.current = apply;
  act(() => {
    result.current.handleRuntimeEvent({type:"document.changed", revision:1, path:"a.py", source:"a"});
    result.current.handleRuntimeEvent({type:"document.changed", revision:2, path:"b.py", source:"b"});
  });
  expect(apply.mock.calls).toEqual([["a.py","a"],["b.py","b"]]);
  expect(result.current.editBase("a.py")).toBe(2);
});

test("a skipped file keeps its base through other writes, conflicts and acknowledgements", () => {
  const {result} = mountRuntime();
  const runtime = result.current;
  runtime.applyRemoteEditRef.current = path => path !== "a.py";
  act(() => {
    runtime.handleRuntimeEvent({type:"document.changed", revision:4, path:"", source:""});
    runtime.handleRuntimeEvent({type:"document.changed", revision:5, path:"a.py", source:"first"});
    runtime.handleRuntimeEvent({type:"document.changed", revision:6, path:"a.py", source:"second"});
    runtime.handleRuntimeEvent({type:"document.changed", revision:7, path:"b.py", source:"b"});
    expect(runtime.editBase("a.py")).toBe(4);
    runtime.handleRuntimeEvent({type:"document.conflict", revision:7, path:"a.py"});
    runtime.handleRuntimeEvent({type:"document.changed", revision:8, path:"", source:""});
  });
  expect(result.current.conflict).toBe("a.py");
  expect(runtime.editBase("a.py")).toBe(4);
  expect(runtime.editBase("b.py")).toBe(8);
  act(() => runtime.reset());
  expect(runtime.editBase("a.py")).toBeUndefined();
  expect(result.current.conflict).toBeUndefined();
});

test("taking a later remote edit releases the old base", () => {
  const {result} = mountRuntime();
  const runtime = result.current;
  runtime.applyRemoteEditRef.current = () => false;
  act(() => runtime.handleRuntimeEvent({type:"document.changed", revision:1, path:"main.py", source:"old"}));
  expect(result.current.conflict).toBe("main.py");
  runtime.applyRemoteEditRef.current = () => true;
  act(() => runtime.handleRuntimeEvent({type:"document.changed", revision:2, path:"main.py", source:"new"}));
  expect(result.current.conflict).toBeUndefined();
  expect(runtime.editBase("main.py")).toBe(2);
});

test("a catalog resolves a conflict only when it replaces the local buffer", () => {
  const local = {path:"main.py", uri:"file:///main.py", source:"local"};
  const options = {versionRef:{current:1}, filesRef:{current:[local]}, setProjectFiles:vi.fn(),
    monacoRef:{current:undefined}, entryRef:{current:"main.py"}, pinnedLogLocationRef:{current:undefined},
    logSourceDecorationsRef:{current:undefined}, setStatus:vi.fn()};
  const {result} = renderHook(() => useRuntimeEvents(options));
  const runtime = result.current;
  runtime.applyRemoteEditRef.current = () => false;
  act(() => runtime.handleRuntimeEvent({type:"document.changed", revision:1, path:local.path, source:"peer"}));
  expect(runtime.editBase(local.path)).toBe(0);
  act(() => runtime.handleRuntimeEvent({type:"project.changed", revision:2, files:[local]}));
  expect(runtime.editBase(local.path)).toBe(0);
  expect(result.current.conflict).toBe(local.path);
  act(() => runtime.handleRuntimeEvent({type:"project.changed", revision:3, files:[{...local, source:"peer"}]}));
  expect(runtime.editBase(local.path)).toBe(3);
  expect(result.current.conflict).toBeUndefined();
});

test("a program that waits for input closes the drawer that lies over its line", () => {
  const {result}=mountRuntime();
  // The run before this one failed, and the drawer opened by itself.
  act(()=>result.current.setDrawer(true));
  act(()=>result.current.handleRuntimeEvent({type:"stdin.open",documentVersion:1,runId:"r"} as never));
  expect(result.current.drawer).toBe(false);
  expect(result.current.stdinRunId).toBe("r");
});
