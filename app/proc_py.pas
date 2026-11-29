(*
This Source Code Form is subject to the terms of the Mozilla Public
License, v. 2.0. If a copy of the MPL was not distributed with this
file, You can obtain one at http://mozilla.org/MPL/2.0/.

Copyright (c) Alexey Torgashin
*)
unit proc_py;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes,
  StrUtils,
  PythonEngine,
  proc_str,
  proc_globdata,
  proc_appvariant,
  fgl;

type
  TAppPythonEventTimes = specialize TFPGMap<string, QWord>;

type
  { TAppPython }

  TAppPython = class
  private
    const NamePrefix = 'xx'; //the same as in py/cudatext_reset_plugins.py
  private
    FInited: boolean;
    FEngine: TPythonEngine;
    FRunning: boolean; //STOCK semantics, set only by RunCommand/RunEvent
    FRunningDepth: integer; //nesting depth of ALL Python entry points
    FSavedThreadState: PPyThreadState;
    FAnyPythonThreadsCached: boolean; //threading.active_count()>1, see AnyPythonThreads
    FLastThreadPollTs: QWord; //last AnyPythonThreads poll tick
    FLastCommandModule: string;
    FLastCommandMethod: string;
    FLastCommandParam: string;
    EventTime: QWord;
    EventTimes: TAppPythonEventTimes;
    LoadedLocals: TStringList;
    LoadedModules: TStringList;
    ModuleMain: PPyObject;
    ModuleCud: PPyObject;
    GlobalsMain: PPyObject;
    GlobalsCud: PPyObject;
    procedure MaskFPU(AValue: boolean);
    procedure BeginRunning;
    procedure EndRunning;
    procedure TimeTrackBegin(var tick: QWord);
    procedure TimeTrackEnd(const AModule: string; var tick: QWord);
    procedure InitModuleMain;
    procedure InitModuleCud;
    procedure ImportCommand(const AObjectName, AModule: string);
    function ImportModuleCached(const AModule: string): PPyObject;
    function IsLoadedLocal(const S: string): boolean;
    function MethodEvalEx(const AObject, AMethod: string; const AParams: array of PPyObject): TAppPyEventResult;
    function MethodEvalObjects(const AObject, AFunc: string; const AParams: array of PPyObject): PPyObject;
  public
    constructor Create;
    destructor Destroy; override;

    procedure Initialize;
    // GIL policy for the UI thread's idle wait: the engine initializes
    // Python on the main thread and never releases the GIL when the
    // thread returns to the OS message loop, so every plugin background
    // thread (threading.Thread, ThreadPoolExecutor) starves while the
    // app is idle -- it can take the GIL only during the microseconds
    // the main thread runs a timer callback. ReleaseGILForIdleWait /
    // ReacquireGILAfterIdleWait let TfmMain hand the interpreter lock
    // to plugin threads for the whole time the main loop has nothing
    // to do (see TfmMain.AppOnIdle in formmain.pas).
    function CanReleaseGILForIdle: boolean;
    function AnyPythonThreads: boolean; //threading.active_count()>1, ~1 Hz poll
    procedure ReleaseGILForIdleWait;
    procedure ReacquireGILAfterIdleWait;
    property Inited: boolean read FInited;
    property Engine: TPythonEngine read FEngine;
    // Stock semantics preserved: true only while RunCommand/RunEvent is
    // on the stack (the ESC key handler reads it). The GIL guard uses
    // FRunningDepth instead, see CanReleaseGILForIdle.
    property IsRunning: boolean read FRunning;
    property LastCommandModule: string read FLastCommandModule;
    property LastCommandMethod: string read FLastCommandMethod;
    property LastCommandParam: string read FLastCommandParam;

    function Eval(const Command: string; UseFileMode: boolean=false): PPyObject;
    procedure Exec(const Command: string);

    function RunCommand(const AModule, AMethod: string;
      const AParams: TAppVariantArray): boolean;
    function RunEvent(const AModule, ACmd: string; AEd: TObject;
      const AParams: TAppVariantArray; ALazy: boolean): TAppPyEventResult;

    function RunModuleFunction(const AModule, AFunc: string;
      const AParams: array of PPyObject;
      const AParamNames: array of string): PPyObject;
    function RunModuleFunction(const AModule, AFunc: string;
      const AParams: array of PPyObject): PPyObject;

    function ValueFromString(const S: string): PPyObject;
    function ValueToString(Obj: PPyObject; QuoteStrings: boolean): string;
    procedure ValueToRecord(Obj: PPyObject; out R: TAppPyEventResult);
    function ObjectToPyInt(Obj: TObject): PPyObject;

    procedure SetDictKey(Obj: PPyObject; const AKey, AValue: string);
    procedure SetDictKey(Obj: PPyObject; const AKey: string; AValue: integer);
    procedure SetDictKey(Obj: PPyObject; const AKey: string; AValue: TObject);

    procedure SetPath(const ADirs: array of string; AAppend: boolean);
    procedure ClearCache;
    procedure DisableTiming;
    function GetTimingReport: string;
  end;

var
  AppPython: TAppPython;

implementation

uses
  ATStringProc_TextBuffer;

{ TAppPython }

constructor TAppPython.Create;
begin
  inherited Create;

  LoadedLocals:= TStringList.Create;
  LoadedLocals.Sorted:= true;
  LoadedLocals.UseLocale:= false;

  LoadedModules:= TStringList.Create;
  LoadedModules.Sorted:= true;
  LoadedModules.UseLocale:= false;

  EventTimes:= TAppPythonEventTimes.Create;
  EventTimes.Sorted:= true;
end;

destructor TAppPython.Destroy;
begin
  //No reacquire here on purpose: OnIdle is unhooked as the FIRST statement
  //of TfmMain.FormDestroy, so no release window can be open when the form
  //is destroyed -- and by the time this destructor runs (unit finalization),
  //the form-owned TPythonEngine is already freed, so touching FEngine here
  //would be a dangling dereference, worse than the nothing we do instead.
  if Assigned(EventTimes) then
    FreeAndNil(EventTimes);
  FreeAndNil(LoadedModules);
  FreeAndNil(LoadedLocals);
  inherited Destroy;
end;

procedure TAppPython.Initialize;
begin
  FInited:= PythonOK;
  if FInited then
    FEngine:= GetPythonEngine;
end;

procedure TAppPython.BeginRunning;
begin
  //Python is single-threaded here (the engine is initialized on and owned
  //by the main thread): any non-main caller must be a plugin worker thread
  //that called a Pascal API firing a synchronous Python event (e.g.
  //ed.set_caret -> on_caret; the ~32 DoPyEvent call sites have no thread
  //marshalling). Off-main we must do NOTHING: touching the interpreter from
  //a thread that does not hold the GIL crashes, and the depth counter is
  //main-thread state. Stock had the same single-thread contract, only
  //undocumented; this makes it explicit and cheap to check.
  if GetCurrentThreadId<>MainThreadID then exit;
  //If a main-thread caller ever arrives while the idle release window is
  //open (GIL away), restore it first -- calling the C API without the lock
  //crashes. Nearly unreachable in practice, but on Windows it is a real
  //path: the idle wait (MsgWaitForMultipleObjects, QS_ALLINPUT) can WAKE
  //for a SENT message; it never DISPATCHES anything itself (MsgWait only
  //signals; the message is delivered by GetMessage inside AppProcessMessages,
  //which runs after the reacquire in the finally), yet any handler reached
  //through other roads while the lock is away lands here. This backstop
  //is exactly what makes that wake path safe.
  if (FRunningDepth=0) and (FSavedThreadState<>nil) then
    ReacquireGILAfterIdleWait;
  Inc(FRunningDepth);
end;

procedure TAppPython.EndRunning;
begin
  if GetCurrentThreadId<>MainThreadID then exit; //see BeginRunning
  if FRunningDepth>0 then
    Dec(FRunningDepth);
end;

function TAppPython.CanReleaseGILForIdle: boolean;
begin
  // Safe to drop the GIL only when NO Python call is active on the main
  // thread. OnIdle is NOT only reached from the outer main loop: it also
  // fires when Python code pumps -- app_idle() calls Application.Idle(Flag)
  // directly (formmain_py_api.inc), and every LCL modal dialog loop ends
  // with Application.Idle(true) -- and such a nested idle could otherwise
  // dispatch handlers that call the C API while the GIL is away: a crash.
  // The DEPTH counter (not the bare stock FRunning, which RunCommand/
  // RunEvent clear in their finally blocks) makes the check correct for
  // nested calls like Exec->Eval and for every other entry point.
  // Main-thread only: Idle itself always runs there, and a worker calling
  // this (e.g. app_idle from a thread) must never trigger a release of a
  // lock that thread does not own.
  Result:= FInited
    and (GetCurrentThreadId=MainThreadID)
    and (FRunningDepth=0) and (FSavedThreadState=nil);
end;

function TAppPython.AnyPythonThreads: boolean;
const
  cPollInterval = 1000; //ms; the poll is a Python call, keep it rare
var
  R: TAppPyEventResult;
begin
  //Gate for the idle GIL release (and the non-Windows waker): release the
  //lock only while plugin background threads actually exist, so users with
  //no threaded plugins pay zero wakeups, zero latency and zero battery.
  //Cached between polls for up to cPollInterval: a thread that just
  //started may wait one interval PLUS one deep-idle wake (TimerAppIdle
  //~1 s) before the handover begins -- about 1-2 s worst case, a fine
  //trade for not running this on every idle tick.
  if FInited and (GetTickCount64-FLastThreadPollTs>cPollInterval) then
  begin
    FLastThreadPollTs:= GetTickCount64;
    //_thread._count(), NOT threading.active_count(): active_count counts
    //threading.Thread objects only, so raw _thread.start_new_thread()
    //threads were invisible -- the gate never opened, the GIL was never
    //released, stock starvation "like there is no fix". _count is
    //CPython's thread-state counter: it sees BOTH kinds (verified live:
    //Thread alive -> 2, raw thread alive -> 1, all dead -> 0; the main
    //thread is not counted, so >0 means "some non-main thread").
    //ValueToRecord CONSUMES its argument (its own finally decrefs it) --
    //the stock MethodEvalEx caller relies on exactly that contract. Do not
    //add a second Py_XDECREF around it: one surplus release per poll would
    //slowly corrupt the True/False singleton on CPython <=3.11 where the
    //bools are mortal (on 3.12+ they are immortal and the bug is silent).
    ValueToRecord(Eval('__import__("_thread")._count()>0'), R);
    FAnyPythonThreadsCached:= R.Val=TAppPyEventValue.True;
  end;
  Result:= FInited and FAnyPythonThreadsCached;
end;

procedure TAppPython.ReleaseGILForIdleWait;
begin
  if not CanReleaseGILForIdle then exit;
  if not Assigned(FEngine.PyEval_SaveThread) then exit;
  // Drop the interpreter lock for as long as the UI thread waits for OS
  // messages: plugin background threads starve otherwise, because the
  // engine's main thread keeps the GIL whenever it is not executing
  // Python bytecode (Py_Initialize acquires it; nothing ever releases it
  // when the thread goes back to the message loop).
  FSavedThreadState:= FEngine.PyEval_SaveThread();
end;

procedure TAppPython.ReacquireGILAfterIdleWait;
begin
  if FSavedThreadState=nil then exit;
  if Assigned(FEngine.PyEval_RestoreThread) then
    FEngine.PyEval_RestoreThread(FSavedThreadState);
  FSavedThreadState:= nil;
end;

procedure TAppPython.ValueToRecord(Obj: PPyObject; out R: TAppPyEventResult);
begin
  R.Val:= TAppPyEventValue.Other;
  R.Str:= '';

  with FEngine do
    if Assigned(Obj) then
    try
      if Pointer(Obj)=Pointer(Py_True) then
        R.Val:= TAppPyEventValue.True
      else
      if Pointer(Obj)=Pointer(Py_False) then
        R.Val:= TAppPyEventValue.False
      else
      if Obj^.ob_type=PyUnicode_Type then
      begin
        R.Val:= TAppPyEventValue.Str;
        R.Str:= PyUnicodeAsUTF8String(Obj);
      end
      else
      if (Obj^.ob_type=PyLong_Type) then
      begin
        R.Val:= TAppPyEventValue.Int;
        R.Int:= PyLong_AsLong(Obj);
      end;
    finally
      Py_XDECREF(Obj);
    end;
end;

function TAppPython.IsLoadedLocal(const S: string): boolean; inline;
var
  N: integer;
begin
  Result:= LoadedLocals.Find(S, N);
end;

procedure TAppPython.DisableTiming;
begin
  FreeAndNil(EventTimes);
end;

function TAppPython.GetTimingReport: string;
const
  cKnownPrefix = 'cuda_';
var
  i: integer;
  tick: QWord;
  SModule: string;
begin
  Result:= ConvertMillisecondsToNiceString((EventTime+5) div 10 * 10);
  Result+= ' (';
  for i:= 0 to EventTimes.Count-1 do
  begin
    tick:= EventTimes.Data[i];
    if i>0 then
      Result+= ', ';
    SModule:= EventTimes.Keys[i];
    if StartsStr(cKnownPrefix, SModule) then
      Delete(SModule, 1, Length(cKnownPrefix));
    Result+=
      SModule+' '+
      ConvertMillisecondsToNiceString(tick);
  end;
  Result+= ')';
end;

procedure TAppPython.InitModuleMain;
begin
  with FEngine do
    if ModuleMain=nil then
    begin
      ModuleMain:= PyImport_AddModule('__main__'); //same as PythonEngine.GetMainModule
      if ModuleMain=nil then
        raise EPythonError.Create('Python: cannot init __main__');
      if GlobalsMain=nil then
        GlobalsMain:= PyModule_GetDict(ModuleMain);
    end;
end;

procedure TAppPython.InitModuleCud;
begin
  with FEngine do
    if ModuleCud=nil then
    begin
      ModuleCud:= PyImport_ImportModule('cudatext');

      //handle import error (e.g. syntax errors)
      if ModuleCud=nil then
        CheckError(False);

      if GlobalsCud=nil then
        GlobalsCud:= PyModule_GetDict(ModuleCud);
    end;
end;

function TAppPython.Eval(const Command: string; UseFileMode: boolean=false): PPyObject;
var
  Mode: integer;
begin
  Result:= nil;
  if not FInited then exit;
  //BeginRunning: Eval runs ARBITRARY code (the Python console), which can
  //pump messages from dialogs -- the idle GIL release must not fire then.
  BeginRunning;
  try
    InitModuleMain;

    if UseFileMode then
      Mode:= file_input
    else
      Mode:= eval_input;

    with FEngine do
    begin
      Traceback.Clear;
      CheckError(False);

      try
        //PythonEngine used PChar(CleanString(Command)) - is it needed?
        Result := PyRun_String(PChar(Command), Mode, GlobalsMain, GlobalsMain); //seems no need separate Locals
        if Result = nil then
          CheckError(False);
        if PyErr_Occurred <> nil then
          CheckError(False);
      except
        on E: Exception do
          MsgLogConsole('ERROR: Exception in CudaText: '+E.Message);
      end;
    end;
  finally
    EndRunning;
  end;
end;

procedure TAppPython.Exec(const Command: string);
begin
  if not FInited then exit;
  BeginRunning;
  try
    with FEngine do
      Py_XDECREF(Eval(Command, true)); //UseFileMode=True to allow running several statements with ";"
  finally
    EndRunning;
  end;
end;

function TAppPython.MethodEvalObjects(const AObject, AFunc: string;
  const AParams: array of PPyObject): PPyObject;
var
  CurrObject, Func, Params: PPyObject;
  i: integer;
begin
  Result:=nil;
  //PyObject_Call runs arbitrary plugin code; count as a Python entry point
  //for the idle GIL guard. Current callers (RunCommand, MethodEvalEx) wrap
  //too, but the depth counter makes nesting safe and this protects any
  //future caller.
  BeginRunning;
  try
    with FEngine do
    begin
      CurrObject:=PyDict_GetItemString(GlobalsMain,PChar(AObject));
      if Assigned(CurrObject) then
      begin
        Func:=PyObject_GetAttrString(CurrObject,PChar(AFunc));
        if Func=nil then
          RaiseError;

        try
          Params:=PyTuple_New(Length(AParams));
          if Assigned(Params) then
            try
              for i:=0 to Length(AParams)-1 do
                if PyTuple_SetItem(Params,i,AParams[i])<>0 then
                  RaiseError;

              try
                MaskFPU(true);
                Result:=PyObject_Call(Func,Params,nil);
                if Result = nil then
                  CheckError(False);
                if PyErr_Occurred <> nil then
                  CheckError(False);
              except
                on E: Exception do
                  MsgLogConsole(Format('ERROR: Exception in CudaText for %s: %s', [AFunc, E.Message]));
              end;
            finally
              Py_DECREF(Params);
            end;
        finally
          Py_DECREF(Func);
        end;
      end;
    end;
  finally
    EndRunning;
  end;
end;

function TAppPython.MethodEvalEx(const AObject, AMethod: string;
  const AParams: array of PPyObject): TAppPyEventResult;
var
  Obj: PPyObject;
begin
  Obj:= MethodEvalObjects(AObject, AMethod, AParams);
  ValueToRecord(Obj, Result);
end;


procedure TAppPython.ImportCommand(const AObjectName, AModule: string);
var
  ObjModule, ObjDict, ObjClass, ObjObject: PPyObject;
begin
  //import + Command() constructor run arbitrary Python module code: count
  //as a Python entry point for the idle GIL guard (callers wrap too; the
  //depth counter makes nesting safe).
  BeginRunning;
  try
    with FEngine do
    begin
      ObjModule:= ImportModuleCached(AModule);
      if Assigned(ObjModule) then
      begin
        ObjDict:= PyModule_GetDict(ObjModule);
        if Assigned(ObjDict) then
        begin
          ObjClass:= PyDict_GetItemString(ObjDict, 'Command');
          if Assigned(ObjClass) then
          try
            try
              MaskFPU(true);
              ObjObject:= PyObject_CallObject(ObjClass, nil);
              if Assigned(ObjObject) then
                PyDict_SetItemString(GlobalsMain, PChar(AObjectName), ObjObject);
              if PyErr_Occurred <> nil then
                CheckError(False);
            except
              on E: Exception do
                MsgLogConsole(Format('ERROR: Exception in CudaText for importing %s: %s', [AModule, E.Message]));
            end;
          finally
            Py_DECREF(ObjClass);
          end;
        end;
      end;
    end;
  finally
    EndRunning;
  end;

  //old slow code:
  //Exec(Format('import %s;%s=%s.Command()', [AModule, AObjectName, AModule]));
end;

function TAppPython.RunCommand(const AModule, AMethod: string; const AParams: TAppVariantArray): boolean;
var
  ObjName: string;
  ParamObjs: array of PPyObject;
  Obj: PPyObject;
  tick: QWord;
  i: integer;
begin
  if not FInited then exit(false);

  BeginRunning;
  FRunning:= true; //stock flag: consumed by the ESC key handler only
  tick:= 0;
  TimeTrackBegin(tick);

  FLastCommandModule:= AModule;
  FLastCommandMethod:= AMethod;
  FLastCommandParam:= '';
  if Length(AParams)>0 then
    if AParams[0].Typ=TAppVariantTypeId.Str then
      FLastCommandParam:= AParams[0].Str;

  ObjName:= NamePrefix+AModule;

  try
    //runs no user code (PyImport_AddModule) but can raise EPythonError,
    //so it must live inside the guard: outside it, that raise leaked the
    //depth counter and the stock FRunning flag for the whole session
    InitModuleMain;

    try
      if not IsLoadedLocal(ObjName) then
      begin
        ImportCommand(ObjName, AModule);
        LoadedLocals.Add(ObjName);
      end;

      ParamObjs:= nil;
      SetLength(ParamObjs, Length(AParams));
      for i:= 0 to Length(AParams)-1 do
        ParamObjs[i]:= AppVariantToPyObject(AParams[i]);

      //Obj:= MethodEval(ObjName, AMethod, AppVariantArrayToString(AParams));
      Obj:= MethodEvalObjects(ObjName, AMethod, ParamObjs);
      if Assigned(Obj) then
        with FEngine do
        begin
          //only check for False
          Result:= Pointer(Obj)<>Pointer(Py_False);
          Py_XDECREF(Obj);
        end;

      if FEngine.PyErr_Occurred <> nil then
        FEngine.CheckError(False);
    except
      on E: Exception do
        MsgLogConsole(Format('ERROR: Exception in CudaText for %s.%s: %s', [AModule, AMethod, E.Message]));
    end;
  finally
    TimeTrackEnd(AModule, tick);
    FRunning:= false; //stock flag
    EndRunning;
  end;
end;

procedure TAppPython.TimeTrackBegin(var tick: QWord);
begin
  if Assigned(EventTimes) then
    tick:= GetTickCount64;
end;

procedure TAppPython.TimeTrackEnd(const AModule: string; var tick: QWord);
var
  i: integer;
begin
  if Assigned(EventTimes) then
  begin
    tick:= GetTickCount64-tick;
    if tick>0 then
    begin
      Inc(EventTime, tick);
      if EventTimes.Find(AModule, i) then
        EventTimes.Data[i]:= EventTimes.Data[i]+tick
      else
        EventTimes[AModule]:= tick;
    end;
  end;
end;

function TAppPython.RunEvent(const AModule, ACmd: string; AEd: TObject;
  const AParams: TAppVariantArray; ALazy: boolean): TAppPyEventResult;
var
  ParamsObj: array of PPyObject;
//
  procedure InitParamsObj;
  var
    ObjEditor, ObjEditorArgs: PPyObject;
    i: integer;
  begin
    SetLength(ParamsObj, Length(AParams)+1);

    //first param must be None or Editor(AEd_handle)
    with FEngine do
      if AEd=nil then
        ParamsObj[0]:= ReturnNone
      else
      begin
        InitModuleCud;
        ObjEditor:= PyDict_GetItemString(GlobalsCud, 'Editor');
        if ObjEditor=nil then
          raise EPythonError.Create('Python: cannot find cudatext.Editor');
        ObjEditorArgs:= PyTuple_New(1);
        try
          try
            PyTuple_SetItem(ObjEditorArgs, 0, PyLong_FromLongLong(PtrInt(AEd)));
            MaskFPU(true);
            ParamsObj[0]:= PyObject_CallObject(ObjEditor, ObjEditorArgs);
            if PyErr_Occurred <> nil then
              CheckError(False);
          except
            on E: Exception do
              MsgLogConsole(Format('ERROR: Exception in CudaText for %s.%s: %s', [AModule, ACmd, E.Message]));
          end;
        finally
          Py_XDECREF(ObjEditorArgs);
        end;
      end;

    for i:= 0 to Length(AParams)-1 do
      ParamsObj[i+1]:= AppVariantToPyObject(AParams[i]);
  end;
  //
var
  ObjName: string;
  tick: QWord;
begin
  Result.Val:= TAppPyEventValue.Other;
  Result.Str:= '';

  if not FInited then exit;
  if EditorParserExceptionMessage<>'' then exit; //avoid on_close API event if parser exception occured

  BeginRunning;
  FRunning:= true; //stock flag: consumed by the ESC key handler only
  tick:= 0;
  TimeTrackBegin(tick);

  ObjName:= NamePrefix+AModule;

  try
    //runs no user code (PyImport_AddModule) but can raise EPythonError,
    //so it must live inside the guard (see RunCommand)
    InitModuleMain;

    try
      if not ALazy then
      begin
        if not IsLoadedLocal(ObjName) then
        begin
          ImportCommand(ObjName, AModule);
          LoadedLocals.Add(ObjName);
        end;

        InitParamsObj;
        Result:= MethodEvalEx(ObjName, ACmd, ParamsObj);
      end
      else
      //lazy event: run only if ObjName is already created
      if IsLoadedLocal(ObjName) then
      begin
        InitParamsObj;
        Result:= MethodEvalEx(ObjName, ACmd, ParamsObj);
      end;

      if FEngine.PyErr_Occurred <> nil then
        FEngine.CheckError(False);
    except
      on E: Exception do
        MsgLogConsole(Format('ERROR: Exception in CudaText for %s.%s: %s', [AModule, ACmd, E.Message]));
    end;
  finally
    //MUST be exception-proof: if EndRunning is skipped (an exception raised
    //while handling another exception, or a non-Exception raise),
    //FRunningDepth leaks at >0 and CanReleaseGILForIdle stays false forever
    //-- the idle GIL release silently stops working for the rest of the
    //session. RunCommand already has this shape; RunEvent now matches it.
    TimeTrackEnd(AModule, tick);
    FRunning:= false; //stock flag
    EndRunning;
  end;
end;

function TAppPython.ImportModuleCached(const AModule: string): PPyObject;
var
  N: integer;
begin
  //PyImport_ImportModule runs arbitrary module-level code: count as a
  //Python entry point for the idle GIL guard.
  BeginRunning;
  try
    if LoadedModules.Find(AModule, N) then
      Result:= PPyObject(LoadedModules.Objects[N])
    else
    begin
      if UiOps.LogPluginIniting then
        MsgLogConsole('Init: '+AModule);

      Result:= FEngine.PyImport_ImportModule(PChar(AModule));

      //handle import error (e.g. syntax errors)
      if Result=nil then
        FEngine.CheckError(False);

      LoadedModules.AddObject(AModule, TObject(Result));
    end;
  finally
    EndRunning;
  end;
end;

function TAppPython.RunModuleFunction(const AModule,AFunc:string;
  const AParams:array of PPyObject;
  const AParamNames:array of string):PPyObject;
var
  Module,ModuleDic,Func,Params,ParamsDic:PPyObject;
  i,UnnamedCount:integer;
begin
  Result:=nil;
  if not FInited then exit;
  BeginRunning;
  try
    with FEngine do
    begin
      Module:=ImportModuleCached(AModule);
      if Assigned(Module) then
      try
        ModuleDic:=PyModule_GetDict(Module);
        if Assigned(ModuleDic) then
        begin
          Func:=PyDict_GetItemString(ModuleDic,PChar(AFunc));
          if Assigned(Func) then
          begin
            UnnamedCount:=Length(AParams)-Length(AParamNames);
            Params:=PyTuple_New(UnnamedCount);
            if Assigned(Params) then
              try
                ParamsDic:=PyDict_New();
                if Assigned(ParamsDic) then
                  try
                    try
                      for i:=0 to UnnamedCount-1 do
                        if PyTuple_SetItem(Params,i,AParams[i])<>0 then
                          RaiseError;
                      for i:=0 to Length(AParamNames)-1 do
                        if PyDict_SetItemString(ParamsDic,PChar(AParamNames[i]),AParams[UnnamedCount+i])<>0 then
                          RaiseError;
                      MaskFPU(true);
                      Result:=PyObject_Call(Func,Params,ParamsDic);
                      if PyErr_Occurred <> nil then
                        CheckError(False);
                    except
                      on E: Exception do
                        MsgLogConsole(Format('ERROR: Exception in CudaText for %s.%s: %s', [AModule, AFunc, E.Message]));
                    end;
                  finally
                    Py_DECREF(ParamsDic);
                  end;
              finally
                Py_DECREF(Params);
              end;
          end;
        end;
      finally
      end;
    end;
  finally
    EndRunning;
  end;
end;

function TAppPython.RunModuleFunction(const AModule, AFunc: string;
  const AParams: array of PPyObject): PPyObject;
var
  Module,ModuleDic,Func,Params:PPyObject;
  i:integer;
begin
  Result:=nil;
  if not FInited then exit;
  BeginRunning;
  try
    with FEngine do
    begin
      Module:=ImportModuleCached(AModule);
      if Assigned(Module) then
      try
        ModuleDic:=PyModule_GetDict(Module);
        if Assigned(ModuleDic) then
        begin
          Func:=PyDict_GetItemString(ModuleDic,PChar(AFunc));
          if Assigned(Func) then
          begin
            Params:=PyTuple_New(Length(AParams));
            if Assigned(Params) then
            try
              try
                for i:=0 to Length(AParams)-1 do
                  if PyTuple_SetItem(Params,i,AParams[i])<>0 then
                    RaiseError;
                MaskFPU(true);
                Result:=PyObject_Call(Func,Params,nil);
                if PyErr_Occurred <> nil then
                  CheckError(False);
              except
                on E: Exception do
                  MsgLogConsole(Format('ERROR: Exception in CudaText for %s.%s: %s', [AModule, AFunc, E.Message]));
              end;
            finally
              Py_DECREF(Params);
            end;
          end;
        end;
      finally
      end;
    end;
  finally
    EndRunning;
  end;
end;


function TAppPython.ValueFromString(const S: string): PPyObject;
var
  Num: Int64;
begin
  if not FInited then exit(nil);
  with FEngine do
  begin
    if S='' then
      Result:= ReturnNone
    else
    if (S[1]='"') or (S[1]='''') then
      Result:= PyUnicodeFromString( Copy(S, 2, Length(S)-2) )
    else
    if S='False' then
      Result:= ReturnFalse
    else
    if S='True' then
      Result:= ReturnTrue
    else
    if TryStrToInt64(S, Num) then
      Result:= PyLong_FromLongLong(Num)
    else
      Result:= ReturnNone;
  end;
end;

function TAppPython.ValueToString(Obj: PPyObject; QuoteStrings: boolean): string;
// the same as TPythonEngine.PyObjectAsString but also quotes str values
var
  s: PPyObject;
  w: UnicodeString;
begin
  Result:= '';
  if not FInited then exit;
  if Obj=nil then exit;

  with FEngine do
  begin
    if PyUnicode_Check(Obj) then
    begin
      w:= PyUnicodeAsString(Obj);
      if QuoteStrings then
        w:= '"'+w+'"';
      Result:= w;
      Exit;
    end;

    s:= PyObject_Str(Obj);
    if Assigned(s) and PyUnicode_Check(s) then
      Result:= PyUnicodeAsUTF8String(s);
    Py_XDECREF(s);
  end;
end;

procedure TAppPython.ClearCache;
var
  i: integer;
  Obj: PPyObject;
begin
  if not FInited then exit;
  LoadedLocals.Clear;

  with FEngine do
    for i:= 0 to LoadedModules.Count-1 do
    begin
      Obj:= PPyObject(LoadedModules.Objects[i]);
      Py_XDECREF(Obj);
    end;
  LoadedModules.Clear;
end;


procedure TAppPython.SetPath(const ADirs: array of string; AAppend: boolean);
var
  S: string;
  i: integer;
begin
  S:= '';
  for i:= 0 to Length(ADirs)-1 do
    S+= 'r"'+ADirs[i]+'",';

  if AAppend then
  begin
    S:= Format('sys.path+=[%s]', [S]);
    //Linux has empty str in sys.path, which causes issue #4242
    S:= 'if "" in sys.path:sys.path.remove("");'+S;
  end
  else
    S:= Format('sys.path=[%s]', [S]);

  Exec(S+';print("Python %d.%d.%d"%sys.version_info[:3])');
end;

procedure TAppPython.MaskFPU(AValue: boolean);
//needed for plugin cuda_palette on Win64, to avoid "floating point exception"
begin
  {$if defined(windows)}
  MaskFPUExceptions(AValue);
  {$endif}
end;

function TAppPython.ObjectToPyInt(Obj: TObject): PPyObject;
begin
  Result:= FEngine.PyLong_FromLongLong(Int64(PtrInt(Obj)))
end;

procedure TAppPython.SetDictKey(Obj: PPyObject; const AKey, AValue: string);
begin
  with FEngine do
    PyDict_SetItemString(Obj, PChar(AKey), PyUnicodeFromString(AValue));
end;

procedure TAppPython.SetDictKey(Obj: PPyObject; const AKey: string; AValue: integer);
begin
  with FEngine do
    PyDict_SetItemString(Obj, PChar(AKey), PyLong_FromLong(AValue));
end;

procedure TAppPython.SetDictKey(Obj: PPyObject; const AKey: string; AValue: TObject);
begin
  with FEngine do
    PyDict_SetItemString(Obj, PChar(AKey), ObjectToPyInt(AValue));
end;


initialization

  AppPython:= TAppPython.Create;

finalization

  FreeAndNil(AppPython);

end.

