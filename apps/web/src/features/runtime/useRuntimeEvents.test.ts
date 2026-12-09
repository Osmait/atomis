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
