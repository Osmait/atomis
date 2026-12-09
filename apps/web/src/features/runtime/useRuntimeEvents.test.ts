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
  const files=[{path:"main.py",uri:"file:///main.py",source:"newest"}];
  act(()=>result.current.handleRuntimeEvent({type:"project.changed",revision:5,files}));
  act(()=>result.current.handleRuntimeEvent({type:"document.changed",revision:4,path:"main.py",source:"older"}));
  act(()=>result.current.handleRuntimeEvent({type:"project.changed",revision:3,files:[]}));
  expect(result.current.revisionRef.current).toBe(5);
  expect(result.current.remoteEdit).toBeUndefined();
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
