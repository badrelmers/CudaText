(*
This Source Code Form is subject to the terms of the Mozilla Public
License, v. 2.0. If a copy of the MPL was not distributed with this
file, You can obtain one at http://mozilla.org/MPL/2.0/.

Copyright (c) Alexey Torgashin
*)
unit proc_dirwatch;
{
Watching of file-changes in folders, issue #6328.

Windows: ReadDirectoryChangesW API, one directory handle per watched
folder, all handles bound to one I/O completion port serviced by a single
thread. If the API cannot be used for some folder (some network shares
reject the call, network drive got disconnected, notify buffer overflowed),
that folder AUTOMATICALLY falls back to time-stamp polling, when option
"file_watch" is "auto". Other OSes: time-stamp polling only.

Option "file_watch" (user.json), values:
  'auto'   - native API + automatic per-folder poll fallback (default)
  'native' - native API only; folders which reject it are not watched by
             this unit, app's TAppNotifThread polls them as before
  'poll'   - no native API at all, everything is polled as before #6328

Two kinds of users:
- app itself (editor frames): registers filenames via DirWatchSyncAppFiles()
  (called by TAppNotifThread every pass); the watcher reacts to changes of
  these files and fires GAppCallback in the main thread; the app then runs
  the same prop-compare + NotifyAboutChange logic as the old loop did,
  so behavior is identical, only the trigger is event-driven
- Python plugins: dirwatch_proc() API -> DirWatchAddFolder/DirWatchRemoveByTag;
  they watch a whole folder and get all events in it via GPluginCallback

Events are ALWAYS delivered in the main thread (Synchronize), never with
locks held.
}

{$mode objfpc}{$H+}
{$ModeSwitch advancedrecords}

interface

uses
  Classes,
  SysUtils,
  syncobjs,
  fgl,
  LazFileUtils,
  proc_files;

const
  //values must match Python constants DIRWATCH_* in cudatext_cmd.py
  DIRWATCH_START       = 0;
  DIRWATCH_STOP        = 1;
  DIRWATCH_DELETE      = 2;
  DIRWATCH_GET_STATE   = 3;

  //result of DirWatchState()
  DIRWATCH_STATE_OFF           = 0;
    //watcher thread not created
  DIRWATCH_STATE_POLL_ONLY     = 1;
    //watching by polling only (non-Windows, or option "file_watch"="poll")
  DIRWATCH_STATE_NATIVE        = 2;
    //native API handles all currently watched folders
  DIRWATCH_STATE_NATIVE_FALLBACK = 3;
    //native API handles some folders, others run poll fallback

  //event kinds, passed to plugin callbacks
  DIRWATCH_EVENT_ADDED    = 0;
  DIRWATCH_EVENT_REMOVED  = 1;
  DIRWATCH_EVENT_MODIFIED = 2;
  DIRWATCH_EVENT_RENAMED  = 3;
    //Windows rename generates 2 records: RENAMED(old name) then RENAMED(new
    //name); a save which does "write temp file + rename" (atomic save) is
    //seen as ADDED(temp)+REMOVED(old)+RENAMED(new), so callers must treat
    //RENAMED/ADDED of an existing file as "modified"

type
  { TDirWatchInfo }

  TDirWatchInfo = record
    Path: string;        //folder path, with trailing path delimiter
    Filename: string;    //filename without path, inside Path
    Action: integer;     //DIRWATCH_EVENT_*
    Native: boolean;     //event came from native API, not from polling
  end;

  TDirWatchAppEvent = procedure(const AInfo: TDirWatchInfo) of object;
  TDirWatchPluginEvent = procedure(const ACallback, AUserTag: string;
    const AInfo: TDirWatchInfo) of object;

{ Global mode: 'auto'/'native'/'poll'. Must be called before any watching
  starts (the app sets it when loading options). Changing it later has no
  effect on already watched folders. }
procedure DirWatchSetMode(const AValue: string);

{ True when the native API is possible and allowed (Windows, mode<>'poll'). }
function DirWatchActiveForApp: boolean;

{ State of the watcher, one of DIRWATCH_STATE_*. }
function DirWatchState: integer;

{ Set callbacks (they run in the main thread). Assign both before watching
  starts. }
procedure DirWatchSetAppCallback(ACallback: TDirWatchAppEvent);
procedure DirWatchSetPluginCallback(ACallback: TDirWatchPluginEvent);

{ Replaces the whole set of app-watched filenames with the given list.
  Called by TAppNotifThread once per pass. Does nothing (except clearing
  the set) when DirWatchActiveForApp is false. }
procedure DirWatchSyncAppFiles(AFiles: TStrings);

{ True when the filename is currently watched by this unit (native mode or
  poll fallback). TAppNotifThread uses it to skip files which are already
  covered by the watcher. }
function DirWatchIsFileWatched(const AFileName: string): boolean;

{ Plugin API: watch folder (non-recursive). ACallback is the full callback
  string 'module=..;func=..;info=..' like timer_proc uses; AUserTag is
  passed back to the callback. If the callback already watches a folder,
  it is moved to the new one. Returns True on success. }
function DirWatchAddFolder(const AFolder, ACallback, AUserTag: string): boolean;

{ Plugin API: stop watching by callback string. Returns True if found. }
function DirWatchRemoveByTag(const ACallback: string): boolean;

{ Stop everything, free the thread. Call on app exit. }
procedure DirWatchAppStop;


implementation

{$ifdef windows}
uses
  Windows;
{$endif}

const
  cMaxAppFiles = 512;
  cMaxFolders = 64;
  cPollIntervalMs = 1000;
  cCompletionTimeoutMs = 250;
  cDirBuffer = 64*1024;

{$ifdef windows}
const
  cFileListDirectory = $0001;
  cFileFlagBackupSemantics = $02000000;
  cFileFlagOverlapped = $40000000;
  cNotifyFilter =
    FILE_NOTIFY_CHANGE_FILE_NAME or   //creates, deletes, renames
    FILE_NOTIFY_CHANGE_LAST_WRITE or  //content saves
    FILE_NOTIFY_CHANGE_SIZE or
    FILE_NOTIFY_CHANGE_CREATION;
  cFileActionAdded = $00000001;
  cFileActionRemoved = $00000002;
  cFileActionModified = $00000003;
  cFileActionRenamedOld = $00000004;
  cFileActionRenamedNew = $00000005;

type
  //FILE_NOTIFY_INFORMATION, declared locally, FPC's Windows unit
  //does not always expose it
  TWinFileNotifyInfo = record
    NextEntryOffset: DWORD;
    Action: DWORD;
    FileNameLength: DWORD; //in bytes
    FileName: array[0..0] of WideChar;
  end;
  PWinFileNotifyInfo = ^TWinFileNotifyInfo;

//Win API imports are declared locally (with name prefix) to not depend on
//the exact declarations in FPC's Windows unit, which differ between
//FPC versions (e.g. ReadDirectoryChangesW.lpBytesReturned: var vs pointer)
function DirWatchReadChanges(
  hDirectory: THandle;
  lpBuffer: Pointer;
  nBufferLength: DWORD;
  bWatchSubtree: BOOL;
  dwNotifyFilter: DWORD;
  lpBytesReturned: PDWORD;
  lpOverlapped: POverlapped;
  lpCompletionRoutine: Pointer): BOOL; stdcall; external 'kernel32' name 'ReadDirectoryChangesW';

function DirWatchCreateIoPort(
  FileHandle: THandle;
  ExistingCompletionPort: THandle;
  CompletionKey: ULONG_PTR;
  NumberOfConcurrentThreads: DWORD): THandle; stdcall; external 'kernel32' name 'CreateIoCompletionPort';

function DirWatchGetQueuedStatus(
  CompletionPort: THandle;
  var lpNumberOfBytesTransferred: DWORD;
  var lpCompletionKey: ULONG_PTR;
  var lpOverlapped: POverlapped;
  dwMilliseconds: DWORD): BOOL; stdcall; external 'kernel32' name 'GetQueuedCompletionStatus';

function DirWatchCancelIo(hFile: THandle): BOOL; stdcall; external 'kernel32' name 'CancelIo';
{$endif}

type
  TFolderWatchMode = (
    fmNative, //ReadDirectoryChangesW is active
    fmPoll,   //polling fallback
    fmDead    //native failed and mode is 'native': not watched here
    );

  { TDirWatchedFileItem }

  TDirWatchedFileItem = class
    FileName: string;  //full filename
    NameOnly: string;  //filename without path
    Props: TAppFileProps; //props at last poll pass (poll fallback)
    WasInited: boolean;   //props were captured, first compare done
    Used: boolean;     //for DirWatchSyncAppFiles
  end;

  { TSnapItem }

  TSnapItem = record
    Name: string;      //original-case filename
    Size: Int64;
    Age: TDateTime;
  end;
  TSnapMap = specialize TFPGMap<string, TSnapItem>;

  { TDirWatchedFolderItem }

  TDirWatchedFolderItem = class
    Handle: Int64;         //id for events
    Path: string;          //folder path with trailing path delimiter
    Mode: TFolderWatchMode;
    Arming: boolean;       //thread-side: folder needs initial arming
    AppFiles: TFPList;     //of TDirWatchedFileItem
    WatchTags: TStringList;       //callback strings of plugins
    WatchUserTags: TStringList;   //user tags, parallel to WatchTags
    Snapshot: TSnapMap;    //for poll of plugin-watched folders
    SnapshotInited: boolean;
    {$ifdef windows}
    DirHandle: THandle;    //INVALID_HANDLE_VALUE when not native
    Overlapped: TOverlapped;
    Buffer: array[0..cDirBuffer-1] of byte;
    {$endif}
    constructor Create;
    destructor Destroy; override;
  end;

  { TDirWatchEventObj }

  TDirWatchEventObj = class
    FolderHandle: Int64;
    Info: TDirWatchInfo;
  end;

  { TDirWatchPluginCall }

  TDirWatchPluginCall = class
    Callback: string;
    UserTag: string;
    Info: TDirWatchInfo;
  end;

  { TDirWatchThread }

  TDirWatchThread = class(TThread)
  private
    FEvents: TFPList; //of TDirWatchEventObj, pending delivery
    procedure DeliverEvents;
    procedure DoPollPass;
    {$ifdef windows}
    procedure ArmFolder(AFolder: TDirWatchedFolderItem);
    procedure HandleNativeResult(AFolder: TDirWatchedFolderItem; ABytes: DWORD);
    {$endif}
  protected
    procedure Execute; override;
  public
    constructor Create;
    destructor Destroy; override;
  end;

var
  GThread: TDirWatchThread = nil;
  GLock: TCriticalSection = nil;
  GFiles: TFPList = nil;    //of TDirWatchedFileItem
  GFolders: TFPList = nil;  //of TDirWatchedFolderItem
  GNextHandle: Int64 = 1;
  GMode: string = 'auto';
  GStopping: boolean = false;
  GAppCallback: TDirWatchAppEvent = nil;
  GPluginCallback: TDirWatchPluginEvent = nil;
  GStopEvent: TEvent = nil;
  GThreadDone: TEvent = nil;
  GPollOnly: boolean = false;

{$ifdef windows}
var
  GPort: THandle = 0;
{$endif}

{ Helpers }

function RemoveStreamSuffix(const AFileName: string): string;
//copy of AppRemoveWindowsStreamSuffix (not exported by proc_files)
{$ifdef windows}
var
  PosSlash, PosColon: integer;
{$endif}
begin
  Result:= AFileName;
  {$ifdef windows}
  PosSlash:= RPos('\', Result);
  if PosSlash=0 then exit;
  PosColon:= Pos(':', Result, PosSlash);
  if PosColon>0 then
    SetLength(Result, PosColon-1);
  {$endif}
end;

function NormalizeFolderPath(APath: string): string;
//returns folder path with trailing path delimiter
begin
  APath:= RemoveStreamSuffix(APath);
  if APath='' then exit('');
  Result:= ExtractFilePath(ExcludeTrailingPathDelimiter(APath));
  if Result='' then
    Result:= APath;
end;

function FileNameInside(const AFullFileName: string): string;
begin
  Result:= ExtractFileName(RemoveStreamSuffix(AFullFileName));
end;

procedure AddEventLocked(AEvents: TFPList; AFolder: TDirWatchedFolderItem;
  const AName: string; AAction: integer; ANative: boolean);
var
  Obj: TDirWatchEventObj;
begin
  Obj:= TDirWatchEventObj.Create;
  Obj.FolderHandle:= AFolder.Handle;
  Obj.Info.Path:= AFolder.Path;
  Obj.Info.Filename:= AName;
  Obj.Info.Action:= AAction;
  Obj.Info.Native:= ANative;
  AEvents.Add(Obj);
end;

function FindFolderByPath(const APath: string): TDirWatchedFolderItem;
var
  i: integer;
begin
  for i:= 0 to GFolders.Count-1 do
  begin
    Result:= TDirWatchedFolderItem(GFolders[i]);
    if SameFileName(Result.Path, APath) then exit;
  end;
  Result:= nil;
end;

function FindFolderByHandle(AHandle: Int64): TDirWatchedFolderItem;
var
  i: integer;
begin
  for i:= 0 to GFolders.Count-1 do
  begin
    Result:= TDirWatchedFolderItem(GFolders[i]);
    if Result.Handle=AHandle then exit;
  end;
  Result:= nil;
end;

function FindFileItem(const AFileName: string): TDirWatchedFileItem;
var
  i: integer;
begin
  for i:= 0 to GFiles.Count-1 do
  begin
    Result:= TDirWatchedFileItem(GFiles[i]);
    if SameFileName(Result.FileName, AFileName) then exit;
  end;
  Result:= nil;
end;

procedure RemoveFolderIfUnused(AFolder: TDirWatchedFolderItem);
begin
  if AFolder=nil then exit;
  if AFolder.AppFiles.Count>0 then exit;
  if AFolder.WatchTags.Count>0 then exit;
  GFolders.Remove(AFolder);
  AFolder.Free;
end;

{ TDirWatchedFolderItem }

constructor TDirWatchedFolderItem.Create;
begin
  inherited Create;
  Handle:= 0;
  Mode:= TFolderWatchMode.fmPoll;
  Arming:= false;
  AppFiles:= TFPList.Create;
  WatchTags:= TStringList.Create;
  WatchUserTags:= TStringList.Create;
  Snapshot:= TSnapMap.Create;
  SnapshotInited:= false;
  {$ifdef windows}
  DirHandle:= INVALID_HANDLE_VALUE;
  {$endif}
end;

destructor TDirWatchedFolderItem.Destroy;
begin
  {$ifdef windows}
  if DirHandle<>INVALID_HANDLE_VALUE then
  begin
    //thread is already stopped here (or never started), so CancelIo
    //from another thread is safe
    DirWatchCancelIo(DirHandle);
    CloseHandle(DirHandle);
    DirHandle:= INVALID_HANDLE_VALUE;
  end;
  {$endif}
  FreeAndNil(WatchUserTags);
  FreeAndNil(WatchTags);
  FreeAndNil(Snapshot);
  FreeAndNil(AppFiles);
  inherited Destroy;
end;

{ TDirWatchThread }

constructor TDirWatchThread.Create;
begin
  //thread must be created suspended: TThread constructor in FPC
  //with CreateSuspended=false runs Execute at once
  inherited Create(false);
  FreeOnTerminate:= false;
  FEvents:= TFPList.Create;
end;

destructor TDirWatchThread.Destroy;
var
  i: integer;
begin
  if FEvents<>nil then
  begin
    for i:= 0 to FEvents.Count-1 do
      TObject(FEvents[i]).Free;
    FreeAndNil(FEvents);
  end;
  inherited Destroy;
end;

{$ifdef windows}
procedure TDirWatchThread.ArmFolder(AFolder: TDirWatchedFolderItem);
var
  NRes: BOOL;
begin
  if AFolder.Mode<>TFolderWatchMode.fmNative then exit;
  if AFolder.DirHandle=INVALID_HANDLE_VALUE then exit;

  FillChar(AFolder.Overlapped, SizeOf(AFolder.Overlapped), 0);
  NRes:= DirWatchReadChanges(
    AFolder.DirHandle,
    @AFolder.Buffer[0],
    SizeOf(AFolder.Buffer),
    false{not subtree},
    cNotifyFilter,
    nil{bytes returned by completion port},
    @AFolder.Overlapped,
    nil{no completion callback: port is used});
  if not NRes then
  begin
    //cannot arm (e.g. dir handle invalidated): degrade this folder
    CloseHandle(AFolder.DirHandle);
    AFolder.DirHandle:= INVALID_HANDLE_VALUE;
    if GMode='native' then
      AFolder.Mode:= TFolderWatchMode.fmDead
    else
      AFolder.Mode:= TFolderWatchMode.fmPoll;
  end;
end;

procedure TDirWatchThread.HandleNativeResult(AFolder: TDirWatchedFolderItem; ABytes: DWORD);
var
  P: PWinFileNotifyInfo;
  W: UnicodeString;
  SName: string;
  NAction: integer;
  NOffset: DWORD;
begin
  if ABytes=0 then
  begin
    //ERROR_NOTIFY_ENUM_DIR: buffer overflowed, events were lost.
    //poll fallback mode: degrade folder to polling, so changed files are
    //still detected by prop-compare; native mode: just re-arm
    if GMode='native' then
      ArmFolder(AFolder)
    else
    begin
      DirWatchCancelIo(AFolder.DirHandle);
      CloseHandle(AFolder.DirHandle);
      AFolder.DirHandle:= INVALID_HANDLE_VALUE;
      AFolder.Mode:= TFolderWatchMode.fmPoll;
    end;
    exit;
  end;

  P:= @AFolder.Buffer[0];
  repeat
    SetLength(W, P^.FileNameLength div 2);
    if Length(W)>0 then
      Move(P^.FileName[0], PWideChar(W)^, P^.FileNameLength);
    SName:= UTF8Encode(W);

    case P^.Action of
      cFileActionAdded:
        NAction:= DIRWATCH_EVENT_ADDED;
      cFileActionRemoved:
        NAction:= DIRWATCH_EVENT_REMOVED;
      cFileActionModified:
        NAction:= DIRWATCH_EVENT_MODIFIED;
      cFileActionRenamedOld:
        NAction:= DIRWATCH_EVENT_REMOVED;
      cFileActionRenamedNew:
        NAction:= DIRWATCH_EVENT_RENAMED;
      else
        NAction:= -1;
    end;
    if NAction>=0 then
      AddEventLocked(FEvents, AFolder, SName, NAction, true);

    NOffset:= P^.NextEntryOffset;
    if NOffset=0 then break;
    P:= PWinFileNotifyInfo(PByte(P)+NOffset);
  until false;

  ArmFolder(AFolder);
end;
{$endif}

procedure TDirWatchThread.DoPollPass;
var
  i, j: integer;
  Folder: TDirWatchedFolderItem;
  FileItem: TDirWatchedFileItem;
  Props: TAppFileProps;
  NAction: integer;
  Rec: TSearchRec;
  SnapNew: TSnapMap;
  Item: TSnapItem;
  Key: string;
  NIdx: integer;
begin
  //caller holds GLock; runs in watcher thread
  for i:= 0 to GFolders.Count-1 do
  begin
    Folder:= TDirWatchedFolderItem(GFolders[i]);
    if Folder.Mode<>TFolderWatchMode.fmPoll then Continue;

    //app-watched files: compare props, one event per changed file
    for j:= 0 to Folder.AppFiles.Count-1 do
    begin
      FileItem:= TDirWatchedFileItem(Folder.AppFiles[j]);
      Props.Init(FileItem.FileName);
      if not FileItem.WasInited then
      begin
        //first poll pass for this file: only capture props, so the
        //current state is not reported as an event
        FileItem.WasInited:= true;
        FileItem.Props:= Props;
        Continue;
      end;
      if FileItem.Props=Props then Continue;

      if Props.Exists and not FileItem.Props.Exists then
        NAction:= DIRWATCH_EVENT_ADDED
      else
      if not Props.Exists and FileItem.Props.Exists then
        NAction:= DIRWATCH_EVENT_REMOVED
      else
        NAction:= DIRWATCH_EVENT_MODIFIED;
      FileItem.Props:= Props;
      AddEventLocked(FEvents, Folder, FileItem.NameOnly, NAction, false);
    end;

    //plugin-watched folders: compare snapshot of the whole folder
    if Folder.WatchTags.Count=0 then Continue;

    SnapNew:= TSnapMap.Create;
    try
      if FindFirst(Folder.Path+AllFilesMask, faAnyFile, Rec)=0 then
      try
        repeat
          if (Rec.Name='.') or (Rec.Name='..') then Continue;
          if (Rec.Attr and faDirectory)<>0 then Continue;
          Item.Name:= Rec.Name;
          Item.Size:= Rec.Size;
          Item.Age:= Rec.TimeStamp;
          SnapNew.Add(lowercase(Rec.Name), Item);
        until FindNext(Rec)<>0;
      finally
        FindClose(Rec);
      end;

      if not Folder.SnapshotInited then
      begin
        //first poll pass: don't report initial listing as ADDED events
        Folder.Snapshot.Assign(SnapNew);
        Folder.SnapshotInited:= true;
      end
      else
      begin
        //report new and changed files
        for j:= 0 to SnapNew.Count-1 do
        begin
          Key:= SnapNew.Keys[j];
          Item:= SnapNew.Data[j];
          NIdx:= Folder.Snapshot.IndexOf(Key);
          if NIdx<0 then
            AddEventLocked(FEvents, Folder, Item.Name, DIRWATCH_EVENT_ADDED, false)
          else
          if (Folder.Snapshot.Data[NIdx].Size<>Item.Size) or
             (Folder.Snapshot.Data[NIdx].Age<>Item.Age) then
            AddEventLocked(FEvents, Folder, Item.Name, DIRWATCH_EVENT_MODIFIED, false);
        end;
        //report deleted files
        for j:= 0 to Folder.Snapshot.Count-1 do
          if SnapNew.IndexOf(Folder.Snapshot.Keys[j])<0 then
            AddEventLocked(FEvents, Folder, Folder.Snapshot.Data[j].Name,
              DIRWATCH_EVENT_REMOVED, false);

        Folder.Snapshot.Assign(SnapNew);
      end;
    finally
      FreeAndNil(SnapNew);
    end;
  end;
end;

procedure TDirWatchThread.DeliverEvents;
var
  i, j: integer;
  Obj: TDirWatchEventObj;
  Folder: TDirWatchedFolderItem;
  FileItem: TDirWatchedFileItem;
  AppInfos: TFPList;    //of TDirWatchEventObj (copies)
  PluginCalls: TFPList; //of TDirWatchPluginCall
  Call: TDirWatchPluginCall;
begin
  //runs in the MAIN thread (Synchronize); callbacks run with no locks held
  AppInfos:= TFPList.Create;
  PluginCalls:= nil;
  try
    GLock.Enter;
    try
      for i:= 0 to FEvents.Count-1 do
      begin
        Obj:= TDirWatchEventObj(FEvents[i]);
        Folder:= FindFolderByHandle(Obj.FolderHandle);
        if Folder=nil then Continue;

        //app files: only events matching a watched filename
        for j:= 0 to Folder.AppFiles.Count-1 do
        begin
          FileItem:= TDirWatchedFileItem(Folder.AppFiles[j]);
          if SameFileName(FileItem.NameOnly, Obj.Info.Filename) then
          begin
            AppInfos.Add(Obj); //Obj is freed below, AppInfos holds only refs
            Break;
          end;
        end;

        //plugin watches: one call per registered callback
        if Folder.WatchTags.Count>0 then
        begin
          if PluginCalls=nil then
            PluginCalls:= TFPList.Create;
          for j:= 0 to Folder.WatchTags.Count-1 do
          begin
            Call:= TDirWatchPluginCall.Create;
            Call.Callback:= Folder.WatchTags[j];
            Call.UserTag:= Folder.WatchUserTags[j];
            Call.Info:= Obj.Info;
            PluginCalls.Add(Call);
          end;
        end;
      end;

      //free event objects AFTER copying infos: AppInfos items are refs to
      //Obj which we are about to free, so copy them instead
      for i:= AppInfos.Count-1 downto 0 do
      begin
        Obj:= TDirWatchEventObj.Create;
        Obj.Info:= TDirWatchEventObj(AppInfos[i]).Info;
        AppInfos[i]:= Obj;
      end;

      for i:= 0 to FEvents.Count-1 do
        TObject(FEvents[i]).Free;
      FEvents.Clear;
    finally
      GLock.Leave;
    end;

    //deliver, lock released
    if Assigned(GAppCallback) then
      for i:= 0 to AppInfos.Count-1 do
        GAppCallback(TDirWatchEventObj(AppInfos[i]).Info);

    if PluginCalls<>nil then
    begin
      if Assigned(GPluginCallback) then
        for i:= 0 to PluginCalls.Count-1 do
        begin
          Call:= TDirWatchPluginCall(PluginCalls[i]);
          GPluginCallback(Call.Callback, Call.UserTag, Call.Info);
        end;
      for i:= 0 to PluginCalls.Count-1 do
        TObject(PluginCalls[i]).Free;
      FreeAndNil(PluginCalls);
    end;
  finally
    for i:= 0 to AppInfos.Count-1 do
      TObject(AppInfos[i]).Free;
    AppInfos.Free;
  end;
end;

procedure TDirWatchThread.Execute;
{$ifdef windows}
var
  NBytes: DWORD;
  PKey: ULONG_PTR;
  POver: POverlapped;
  bOk: boolean;
  NIdx: DWORD;
  Folder: TDirWatchedFolderItem;
{$endif}
var
  NTickLastPoll: QWord;
begin
  NTickLastPoll:= 0;

  {$ifdef windows}
  if GPort<>0 then
  begin
    while not Terminated do
    begin
      //arm folders which need it (new or re-created)
      GLock.Enter;
      try
        for NIdx:= 0 to GFolders.Count-1 do
        begin
          Folder:= TDirWatchedFolderItem(GFolders[NIdx]);
          if Folder.Arming then
          begin
            Folder.Arming:= false;
            ArmFolder(Folder);
          end;
        end;
      finally
        GLock.Leave;
      end;

      while not Terminated do
      begin
        bOk:= DirWatchGetQueuedStatus(GPort, NBytes, PKey, POver, cCompletionTimeoutMs);
        if Terminated then break;
        if GStopEvent.WaitFor(0)=wrSignaled then break;

        if bOk then
        begin
          GLock.Enter;
          try
            Folder:= TDirWatchedFolderItem(PKey);
            if FindFolderByHandle(Folder.Handle)<>nil then
              HandleNativeResult(Folder, NBytes);
          finally
            GLock.Leave;
          end;
        end;

        if FEvents.Count>0 then
          Synchronize(@DeliverEvents);

        //periodic poll pass for fallback folders
        if GetTickCount64-NTickLastPoll>=cPollIntervalMs then
        begin
          NTickLastPoll:= GetTickCount64;
          GLock.Enter;
          try
            DoPollPass;
          finally
            GLock.Leave;
          end;
          if FEvents.Count>0 then
            Synchronize(@DeliverEvents);
        end;
      end;

      if not Terminated then
        if GStopEvent.WaitFor(0)=wrSignaled then break;
      //loop again to re-arm folders (folder set changed while we waited)
    end;
  end
  else
  {$endif}
  begin
    //poll-only loop (non-Windows, or mode 'poll' on Windows)
    while not Terminated do
    begin
      if GStopEvent.WaitFor(cPollIntervalMs)=wrSignaled then break;
      if Terminated then break;

      GLock.Enter;
      try
        DoPollPass;
      finally
        GLock.Leave;
      end;
      if FEvents.Count>0 then
        Synchronize(@DeliverEvents);
    end;
  end;

  if GThreadDone<>nil then
    GThreadDone.SetEvent;
end;

{ Public API }

procedure DirWatchSetMode(const AValue: string);
begin
  GMode:= AValue;
  {$ifdef windows}
  GPollOnly:= (GMode='poll');
  {$else}
  GPollOnly:= true;
  {$endif}
end;

function DirWatchActiveForApp: boolean;
begin
  {$ifdef windows}
  Result:= not GPollOnly;
  {$else}
  Result:= false;
  {$endif}
end;

function DirWatchState: integer;
var
  i: integer;
  bNative, bPoll: boolean;
begin
  if not DirWatchActiveForApp then
  begin
    if GThread<>nil then
      Result:= DIRWATCH_STATE_POLL_ONLY
    else
      Result:= DIRWATCH_STATE_OFF;
    exit;
  end;

  GLock.Enter;
  try
    if GThread=nil then
      exit(DIRWATCH_STATE_OFF);

    bNative:= false;
    bPoll:= false;
    for i:= 0 to GFolders.Count-1 do
      case TDirWatchedFolderItem(GFolders[i]).Mode of
        TFolderWatchMode.fmNative:
          bNative:= true;
        TFolderWatchMode.fmPoll:
          bPoll:= true;
        else;
      end;

    if bNative and bPoll then
      exit(DIRWATCH_STATE_NATIVE_FALLBACK);
    if bNative then
      exit(DIRWATCH_STATE_NATIVE);
    exit(DIRWATCH_STATE_POLL_ONLY);
  finally
    GLock.Leave;
  end;
end;

procedure DirWatchSetAppCallback(ACallback: TDirWatchAppEvent);
begin
  GAppCallback:= ACallback;
end;

procedure DirWatchSetPluginCallback(ACallback: TDirWatchPluginEvent);
begin
  GPluginCallback:= ACallback;
end;

procedure StartThreadIfNeeded;
begin
  if GStopping then exit;
  if GThread<>nil then exit;
  {$ifdef windows}
  if not GPollOnly then
  begin
    GPort:= DirWatchCreateIoPort(INVALID_HANDLE_VALUE, 0, 0, 1);
    if GPort=0 then
    begin
      //cannot create port: all folders will poll
      GPollOnly:= true;
    end;
  end;
  {$endif}
  GThread:= TDirWatchThread.Create;
end;

procedure TryFolderNative(AFolder: TDirWatchedFolderItem);
{$ifdef windows}
var
  h: THandle;
{$endif}
begin
  {$ifndef windows}
  //non-Windows: never native
  AFolder.Mode:= TFolderWatchMode.fmPoll;
  exit;
  {$endif}

  {$ifdef windows}
  if GPollOnly then
  begin
    AFolder.Mode:= TFolderWatchMode.fmPoll;
    exit;
  end;

  h:= CreateFileW(
    PWideChar(UTF8Decode(AFolder.Path)),
    cFileListDirectory,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil,
    OPEN_EXISTING,
    cFileFlagBackupSemantics or cFileFlagOverlapped,
    0);
  if h=INVALID_HANDLE_VALUE then
  begin
    //some network shares (SMB1 servers, some NAS) reject the notify API;
    //disconnected network drives also fail here. auto mode: poll fallback;
    //native mode: folder is not watched by this unit at all
    if GMode='native' then
      AFolder.Mode:= TFolderWatchMode.fmDead
    else
      AFolder.Mode:= TFolderWatchMode.fmPoll;
    exit;
  end;

  if DirWatchCreateIoPort(h, GPort, ULONG_PTR(AFolder), 0)<>GPort then
  begin
    CloseHandle(h);
    AFolder.Mode:= TFolderWatchMode.fmPoll;
    exit;
  end;

  AFolder.DirHandle:= h;
  AFolder.Mode:= TFolderWatchMode.fmNative;
  AFolder.Arming:= true; //thread arms it on next outer-loop pass
  {$endif}
end;

function EnsureFolder(const APath: string): TDirWatchedFolderItem;
begin
  Result:= FindFolderByPath(APath);
  if Result<>nil then exit;
  if GFolders.Count>=cMaxFolders then exit(nil);

  Result:= TDirWatchedFolderItem.Create;
  Result.Handle:= GNextHandle;
  Inc(GNextHandle);
  Result.Path:= APath;
  GFolders.Add(Result);

  StartThreadIfNeeded;
  TryFolderNative(Result);
end;

procedure DirWatchSyncAppFiles(AFiles: TStrings);
var
  i, j: integer;
  Folder: TDirWatchedFolderItem;
  FileItem: TDirWatchedFileItem;
  SFileName, SFolder: string;
begin
  GLock.Enter;
  try
    if GStopping then exit;

    for i:= 0 to GFiles.Count-1 do
      TDirWatchedFileItem(GFiles[i]).Used:= false;

    //register files only when native watching is active for the app;
    //otherwise the old TAppNotifThread polling covers everything
    if DirWatchActiveForApp then
      for i:= 0 to AFiles.Count-1 do
      begin
        SFileName:= RemoveStreamSuffix(AFiles[i]);
        if SFileName='' then Continue;

        FileItem:= FindFileItem(SFileName);
        if FileItem=nil then
        begin
          if GFiles.Count>=cMaxAppFiles then Continue;
          SFolder:= NormalizeFolderPath(SFileName);
          Folder:= EnsureFolder(SFolder);
          if Folder=nil then Continue;
          if Folder.Mode=TFolderWatchMode.fmDead then Continue;

          FileItem:= TDirWatchedFileItem.Create;
          FileItem.FileName:= SFileName;
          FileItem.NameOnly:= FileNameInside(SFileName);
          FileItem.Props.Init(SFileName);
          GFiles.Add(FileItem);
          Folder.AppFiles.Add(FileItem);
        end;
        FileItem.Used:= true;
      end;

    //remove files which are gone from the list
    for i:= GFiles.Count-1 downto 0 do
    begin
      FileItem:= TDirWatchedFileItem(GFiles[i]);
      if FileItem.Used then Continue;
      for j:= 0 to GFolders.Count-1 do
      begin
        Folder:= TDirWatchedFolderItem(GFolders[j]);
        if Folder.AppFiles.IndexOf(FileItem)>=0 then
          Folder.AppFiles.Remove(FileItem);
      end;
      GFiles.Delete(i);
      FileItem.Free;
    end;

    for i:= GFolders.Count-1 downto 0 do
      RemoveFolderIfUnused(TDirWatchedFolderItem(GFolders[i]));
  finally
    GLock.Leave;
  end;
end;

function DirWatchIsFileWatched(const AFileName: string): boolean;
var
  FileItem: TDirWatchedFileItem;
  Folder: TDirWatchedFolderItem;
  i: integer;
begin
  Result:= false;
  if GThread=nil then exit;

  GLock.Enter;
  try
    FileItem:= FindFileItem(RemoveStreamSuffix(AFileName));
    if FileItem=nil then exit;
    for i:= 0 to GFolders.Count-1 do
    begin
      Folder:= TDirWatchedFolderItem(GFolders[i]);
      if Folder.AppFiles.IndexOf(FileItem)>=0 then
        exit(Folder.Mode<>TFolderWatchMode.fmDead);
    end;
  finally
    GLock.Leave;
  end;
end;

function DirWatchAddFolder(const AFolder, ACallback, AUserTag: string): boolean;
var
  Folder: TDirWatchedFolderItem;
  SPath, SCallback: string;
  i, N: integer;
begin
  Result:= false;
  SCallback:= ACallback;
  if SCallback='' then exit;
  if AFolder='' then exit;
  if not DirectoryExistsUTF8(AFolder) then exit;

  GLock.Enter;
  try
    if GStopping then exit;

    //callback already watches a folder? move it to the new one
    for i:= GFolders.Count-1 downto 0 do
    begin
      Folder:= TDirWatchedFolderItem(GFolders[i]);
      N:= Folder.WatchTags.IndexOf(SCallback);
      if N>=0 then
      begin
        Folder.WatchTags.Delete(N);
        Folder.WatchUserTags.Delete(N);
        RemoveFolderIfUnused(Folder);
        Break;
      end;
    end;

    SPath:= NormalizeFolderPath(AFolder);
    Folder:= EnsureFolder(SPath);
    if Folder=nil then exit;
    if Folder.Mode=TFolderWatchMode.fmDead then exit;

    Folder.WatchTags.Add(SCallback);
    Folder.WatchUserTags.Add(AUserTag);
    Result:= true;
  finally
    GLock.Leave;
  end;
end;

function DirWatchRemoveByTag(const ACallback: string): boolean;
var
  Folder: TDirWatchedFolderItem;
  i, N: integer;
begin
  Result:= false;
  if ACallback='' then exit;

  GLock.Enter;
  try
    for i:= GFolders.Count-1 downto 0 do
    begin
      Folder:= TDirWatchedFolderItem(GFolders[i]);
      N:= Folder.WatchTags.IndexOf(ACallback);
      if N>=0 then
      begin
        Folder.WatchTags.Delete(N);
        Folder.WatchUserTags.Delete(N);
        Result:= true;
      end;
      RemoveFolderIfUnused(Folder);
    end;
  finally
    GLock.Leave;
  end;
end;

procedure DirWatchAppStop;
var
  i: integer;
begin
  GStopping:= true;
  if GStopEvent<>nil then
    GStopEvent.SetEvent;

  if GThread<>nil then
  begin
    GThread.Terminate;
    //wait up to 2s; on timeout don't free anything (app is exiting),
    //leaking is safer than freeing while the thread still runs
    if (GThreadDone<>nil) and (GThreadDone.WaitFor(2000)=wrSignaled) then
    begin
      GLock.Enter;
      try
        for i:= 0 to GFiles.Count-1 do
          TObject(GFiles[i]).Free;
        GFiles.Clear;
        for i:= 0 to GFolders.Count-1 do
          TObject(GFolders[i]).Free;
        GFolders.Clear;
      finally
        GLock.Leave;
      end;
      FreeAndNil(GThread);
    end;
  end;

  {$ifdef windows}
  if GPort<>0 then
  begin
    CloseHandle(GPort);
    GPort:= 0;
  end;
  {$endif}
end;

initialization
  GLock:= TCriticalSection.Create;
  GFiles:= TFPList.Create;
  GFolders:= TFPList.Create;
  GStopEvent:= TEvent.Create(nil, true, false, '');
  GThreadDone:= TEvent.Create(nil, true, false, '');
  {$ifndef windows}
  GPollOnly:= true;
  {$endif}

finalization
  try
    DirWatchAppStop;
  except
  end;
  FreeAndNil(GStopEvent);
  FreeAndNil(GThreadDone);
  FreeAndNil(GFiles);
  FreeAndNil(GFolders);
  FreeAndNil(GLock);

end.
