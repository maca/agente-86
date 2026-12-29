module PiWebchat.Protocol exposing
    ( Block(..)
    , Message(..)
    , ApprovalRecord
    , ApprovalPhase(..)
    , Usage
    , emptyUsage
    , SessionMeta
    , SessionStatus(..)
    , SessionCapabilities
    , defaultCapabilities
    , AgentStatus(..)
    , Linkage(..)
    , ToolState
    , ToolStatus(..)
    , Task
    , TaskStatus(..)
    , QueueMode(..)
    , QueueItemStatus(..)
    , QueueItem
    , Snapshot
    , ServerEvent(..)
    , DeltaKind(..)
    , NoticeLevel(..)
    , Command
    , CommandAction(..)
    , command
    , decodeServerEvent
    , decodeSnapshot
    , decodeSessionMeta
    , decodeTask
    , decodeToolState
    , decodeDurable
    , encodeCommand
    )

{-| The wire types shared with the daemon.

The daemon speaks the constants in `docs/PROTOCOL.md`. Decoding is deliberately
lenient: pi messages gain fields over time, and an unknown block or message is
kept as raw JSON instead of breaking the stream.


# Types

@docs Block, Message, ApprovalRecord, ApprovalPhase, Usage, emptyUsage, SessionMeta, SessionStatus, SessionCapabilities, defaultCapabilities, AgentStatus, Linkage, ToolState, ToolStatus, Task, TaskStatus, QueueMode, QueueItemStatus, QueueItem, Snapshot


# Events

@docs ServerEvent, DeltaKind, NoticeLevel, decodeServerEvent, decodeSnapshot, decodeSessionMeta, decodeTask, decodeToolState, decodeDurable


# Commands

@docs Command, CommandAction, command, encodeCommand

-}

import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode


{-| A piece of message content.
-}
type Block
    = Text String
    | Thinking { text : String, redacted : Bool }
    | ToolCall { id : String, name : String, arguments : Decode.Value }
    | Image { mimeType : String, data : String }
    | UnknownBlock Decode.Value


{-| A pi message as stored in the session file.
-}
type Message
    = UserMessage { content : List Block, timestamp : Maybe Int }
    | AssistantMessage
        { content : List Block
        , model : Maybe String
        , provider : Maybe String
        , usage : Usage
        , stopReason : Maybe String
        , errorMessage : Maybe String
        , timestamp : Maybe Int
        }
    | ToolResultMessage
        { toolCallId : String
        , toolName : String
        , content : List Block
        , details : Maybe Decode.Value
        , isError : Bool
        , timestamp : Maybe Int
        }
    | BashExecutionMessage
        { command : String
        , output : String
        , exitCode : Maybe Int
        , cancelled : Bool
        , truncated : Bool
        , timestamp : Maybe Int
        }
    | CustomMessage
        { customType : String
        , content : List Block
        , display : Bool
        , details : Maybe Decode.Value
        , timestamp : Maybe Int
        }
    | CompactionSummaryMessage
        { summary : String
        , tokensBefore : Maybe Int
        , timestamp : Maybe Int
        }
    | BranchSummaryMessage
        { summary : String
        , timestamp : Maybe Int
        }
    | SystemMessage { content : List Block, timestamp : Maybe Int }
    | ApprovalRecordMessage ApprovalRecord
    | OtherMessage { role : String, raw : Decode.Value }


{-| One line of a session's pass-sandbox approval history, as pi keeps it in
the session file. The sandboxed agent can write that file, so a record is only
ever shown, never acted on.
-}
type alias ApprovalRecord =
    { id : String
    , scope : String
    , phase : ApprovalPhase
    , timestamp : Maybe Int
    }


{-| A prompt appeared (how it was linked to the session), or was resolved (the outcome).
-}
type ApprovalPhase
    = RecordPending { kind : String, entry : String, dir : String, action : Maybe String, link : String }
    | RecordResolved String


{-| Token and cost accounting from a model call.
-}
type alias Usage =
    { input : Int
    , output : Int
    , cacheRead : Int
    , cacheWrite : Int
    , cost : Float
    }


{-| -}
emptyUsage : Usage
emptyUsage =
    { input = 0
    , output = 0
    , cacheRead = 0
    , cacheWrite = 0
    , cost = 0
    }


{-| -}
type SessionStatus
    = Idle
    | Running
    | WaitingUi
    | Offline
    | Ended


{-| Which commands the daemon can route to a session.
-}
type alias SessionCapabilities =
    { prompt : Bool
    , steer : Bool
    , followUp : Bool
    , abort : Bool
    , compact : Bool
    , newSession : Bool
    , model : Bool
    , thinking : Bool
    , research : Bool
    , rename : Bool
    , delete : Bool
    }


{-| Backwards-compatible defaults for metadata that omits capabilities.
-}
defaultCapabilities : SessionCapabilities
defaultCapabilities =
    { prompt = True
    , steer = True
    , followUp = True
    , abort = True
    , compact = True
    , newSession = True
    , model = True
    , thinking = True
    , research = False
    , rename = False
    , delete = False
    }


{-| Lifecycle of a pi-subagents child agent.
-}
type AgentStatus
    = AgentQueued
    | AgentRunning
    | AgentCompleted
    | AgentFailed
    | AgentAborted
    | AgentStopped
    | AgentEnded


{-| How a child session was attached to its parent.
-}
type Linkage
    = Exact
    | Inferred


{-| What the hub knows about a session.
-}
type alias SessionMeta =
    { id : String
    , name : Maybe String
    , cwd : Maybe String
    , model : Maybe String
    , models : List String
    , thinkingLevel : Maybe String
    , thinkingLevels : List String
    , research : Maybe Bool
    , status : SessionStatus
    , controllable : Bool
    , capabilities : SessionCapabilities
    , usage : Usage
    , contextPercent : Maybe Float
    , compacting : Bool
    , pid : Maybe Int
    , parentId : Maybe String
    , forkedFrom : Maybe String
    , agentId : Maybe String
    , agentType : Maybe String
    , agentDescription : Maybe String
    , agentStatus : Maybe AgentStatus
    , depth : Maybe Int
    , linkage : Maybe Linkage
    , order : Maybe Float
    , createdAt : Maybe Float
    , startedAt : Maybe Float
    , completedAt : Maybe Float
    , updatedAt : Float
    }


{-| -}
type ToolStatus
    = ToolRunning
    | ToolDone
    | ToolError


{-| A tool call that is executing or just finished.
-}
type alias ToolState =
    { toolCallId : String
    , toolName : String
    , status : ToolStatus
    , partial : Maybe String
    , startedAt : Float
    , durationMs : Maybe Int
    }


{-| A harness task from pi's TaskCreate/TaskUpdate task list.
-}
type alias Task =
    { id : String
    , subject : String
    , description : String
    , status : TaskStatus
    , activeForm : Maybe String
    , owner : Maybe String
    , blocks : List String
    , blockedBy : List String
    , createdAt : Maybe Float
    , updatedAt : Maybe Float
    }


{-| Task progress state persisted by pi-tasks.
-}
type TaskStatus
    = TaskPending
    | TaskInProgress
    | TaskCompleted


{-| How a queued user message will be delivered.
-}
type QueueMode
    = QueueSteer
    | QueueFollowUp


{-| `QueueQueued` is pi's own pending queue; `QueueFailed` is a send pi refused.
-}
type QueueItemStatus
    = QueueQueued
    | QueueFailed


{-| A queued steer or follow-up message and its delivery state.
-}
type alias QueueItem =
    { id : String
    , text : String
    , mode : QueueMode
    , order : Int
    , status : QueueItemStatus
    , createdAt : Maybe Float
    , updatedAt : Maybe Float
    , error : Maybe String
    }


{-| What the browser needs to draw one session from scratch.
-}
type alias Snapshot =
    { meta : SessionMeta
    , messages : List Message
    , partial : Maybe Message
    , tools : List ToolState
    , tasks : List Task
    , queue : List QueueItem
    , seq : Int
    }


{-| -}
type DeltaKind
    = TextDelta
    | ThinkingDelta


{-| -}
type NoticeLevel
    = NoticeInfo
    | NoticeWarning
    | NoticeError


{-| Everything the daemon pushes over SSE.
-}
type ServerEvent
    = Sessions (List SessionMeta)
    | Meta String SessionMeta
    | Message String Message
    | Partial String (Maybe Message)
    | Delta String Int DeltaKind String
    | Tool String ToolState
    | Tasks String (List Task)
    | Queue String (List QueueItem)
    | Notice String NoticeLevel String
    | Removed String
    | Sequenced Int ServerEvent
    | Ignored


{-| -}
type alias Command =
    { sessionId : String
    , action : CommandAction
    }


{-| -}
type CommandAction
    = Prompt String (Maybe String)
    | Abort
    | Compact (Maybe String)
    | ClearQueue
    | New
    | SetModel String
    | SetThinking String


{-| -}
command : String -> CommandAction -> Command
command sessionId action =
    { sessionId = sessionId, action = action }


{-| Encode a command for `POST /api/command`.
-}
encodeCommand : Command -> Encode.Value
encodeCommand cmd =
    Encode.object
        (List.concat
            [ [ ( "sessionId", Encode.string cmd.sessionId ) ]
            , case cmd.action of
                Prompt text mode ->
                    [ ( "action", Encode.string "prompt" )
                    , ( "text", Encode.string text )
                    ]
                        ++ (case mode of
                                Just m ->
                                    [ ( "mode", Encode.string m ) ]

                                Nothing ->
                                    []
                           )

                Abort ->
                    [ ( "action", Encode.string "abort" ) ]

                Compact focus ->
                    [ ( "action", Encode.string "compact" ) ]
                        ++ (case focus of
                                Just f ->
                                    [ ( "text", Encode.string f ) ]

                                Nothing ->
                                    []
                           )

                ClearQueue ->
                    [ ( "action", Encode.string "clearQueue" ) ]

                New ->
                    [ ( "action", Encode.string "new" ) ]

                SetModel model ->
                    [ ( "action", Encode.string "model" )
                    , ( "model", Encode.string model )
                    ]

                SetThinking level ->
                    [ ( "action", Encode.string "thinking" )
                    , ( "level", Encode.string level )
                    ]
            ]
        )



-- DECODERS


{-| Decode one SSE event. Unknown event types decode to `Ignored`.
-}
decodeServerEvent : Decode.Value -> Result String ServerEvent
decodeServerEvent =
    Decode.decodeValue serverEventDecoder >> Result.mapError Decode.errorToString


serverEventDecoder : Decoder ServerEvent
serverEventDecoder =
    Decode.oneOf
        [ Decode.map2 Sequenced
            (Decode.field "seq" Decode.int)
            baseServerEventDecoder
        , baseServerEventDecoder
        ]


baseServerEventDecoder : Decoder ServerEvent
baseServerEventDecoder =
    Decode.field "t" Decode.string
        |> Decode.andThen
            (\t ->
                case t of
                    "sessions" ->
                        Decode.field "sessions" (Decode.list decodeSessionMeta)
                            |> Decode.map Sessions

                    "meta" ->
                        Decode.map2 Meta
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "meta" decodeSessionMeta)

                    "message" ->
                        Decode.map2 Message
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "message" decodeMessage)

                    "partial" ->
                        Decode.map2 Partial
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "message" (Decode.nullable decodeMessage))

                    "delta" ->
                        Decode.map4 Delta
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "contentIndex" Decode.int)
                            (Decode.field "kind" deltaKindDecoder)
                            (Decode.field "delta" Decode.string)

                    "tool" ->
                        Decode.map2 Tool
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "tool" decodeToolState)

                    "tasks" ->
                        Decode.map2 Tasks
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "tasks" (Decode.list decodeTask))

                    "queue" ->
                        Decode.map2 Queue
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "queue" decodeQueueList)

                    "notice" ->
                        Decode.map3 Notice
                            (Decode.field "sessionId" Decode.string)
                            (Decode.field "level" noticeLevelDecoder)
                            (Decode.field "text" Decode.string)

                    "removed" ->
                        Decode.map Removed (Decode.field "sessionId" Decode.string)

                    _ ->
                        Decode.succeed Ignored
            )


{-| Decode `GET /api/snapshot`.
-}
decodeSnapshot : Decode.Value -> Result String Snapshot
decodeSnapshot =
    Decode.decodeValue snapshotDecoder >> Result.mapError Decode.errorToString


snapshotDecoder : Decoder Snapshot
snapshotDecoder =
    Decode.map7 Snapshot
        (Decode.field "meta" decodeSessionMeta)
        (optionalList "messages" decodeMessage)
        (Decode.maybe (Decode.field "partial" decodeMessage))
        (optionalList "tools" decodeToolState)
        (optionalList "tasks" decodeTask)
        (withDefault [] (Decode.field "queue" decodeQueueList))
        (withDefault 0 (Decode.field "seq" Decode.int))


deltaKindDecoder : Decoder DeltaKind
deltaKindDecoder =
    Decode.string
        |> Decode.map
            (\kind ->
                if kind == "thinking" then
                    ThinkingDelta

                else
                    TextDelta
            )


noticeLevelDecoder : Decoder NoticeLevel
noticeLevelDecoder =
    Decode.string
        |> Decode.map
            (\level ->
                if level == "error" then
                    NoticeError

                else if level == "warning" then
                    NoticeWarning

                else
                    NoticeInfo
            )


{-| Decode a `SessionMeta`; only `id` is required.
-}
decodeSessionMeta : Decoder SessionMeta
decodeSessionMeta =
    Decode.map8
        (\id name cwd model models thinkingLevel thinkingLevels status ->
            \controllable usage contextPercent compacting pid parentId updatedAt ->
                \forkedFrom agentId agentType agentDescription agentStatus depth linkage order ->
                    \createdAt startedAt completedAt capabilities research ->
                        { id = id
                        , name = name
                        , cwd = cwd
                        , model = model
                        , models = models
                        , thinkingLevel = thinkingLevel
                        , thinkingLevels = thinkingLevels
                        , research = research
                        , status = status
                        , controllable = controllable
                        , capabilities = capabilities
                        , usage = usage
                        , contextPercent = contextPercent
                        , compacting = compacting
                        , pid = pid
                        , parentId = parentId
                        , forkedFrom = forkedFrom
                        , agentId = agentId
                        , agentType = agentType
                        , agentDescription = agentDescription
                        , agentStatus = agentStatus
                        , depth = depth
                        , linkage = linkage
                        , order = order
                        , createdAt = createdAt
                        , startedAt = startedAt
                        , completedAt = completedAt
                        , updatedAt = updatedAt
                        }
        )
        (Decode.field "id" Decode.string)
        (Decode.maybe (Decode.field "name" Decode.string))
        (Decode.maybe (Decode.field "cwd" Decode.string))
        (Decode.maybe (Decode.field "model" Decode.string))
        (optionalList "models" Decode.string)
        (Decode.maybe (Decode.field "thinkingLevel" Decode.string))
        (optionalList "thinkingLevels" Decode.string)
        statusDecoder
        |> Decode.andThen
            (\construct ->
                Decode.map7 construct
                    (withDefault True (Decode.field "controllable" Decode.bool))
                    (withDefault emptyUsage (Decode.field "usage" decodeUsage))
                    (Decode.maybe (Decode.field "contextPercent" Decode.float))
                    (withDefault False (Decode.field "compacting" Decode.bool))
                    (Decode.maybe (Decode.field "pid" Decode.int))
                    (Decode.maybe (Decode.field "parentId" Decode.string))
                    (withDefault 0 (Decode.field "updatedAt" Decode.float))
            )
        |> Decode.andThen
            (\construct ->
                Decode.map8 construct
                    (Decode.maybe (Decode.field "forkedFrom" Decode.string))
                    (Decode.maybe (Decode.field "agentId" Decode.string))
                    (Decode.maybe (Decode.field "agentType" Decode.string))
                    (Decode.maybe (Decode.field "agentDescription" Decode.string))
                    (Decode.maybe (Decode.field "agentStatus" agentStatusDecoder))
                    (Decode.maybe (Decode.field "depth" Decode.int))
                    (Decode.maybe (Decode.field "linkage" linkageDecoder))
                    (Decode.maybe (Decode.field "order" Decode.float))
            )
        |> Decode.andThen
            (\construct ->
                Decode.map5 construct
                    (Decode.maybe (Decode.field "createdAt" Decode.float))
                    (Decode.maybe (Decode.field "startedAt" Decode.float))
                    (Decode.maybe (Decode.field "completedAt" Decode.float))
                    (withDefault defaultCapabilities (Decode.field "capabilities" decodeCapabilities))
                    (Decode.maybe (Decode.field "research" Decode.bool))
            )


statusDecoder : Decoder SessionStatus
statusDecoder =
    withDefault Offline
        (Decode.field "status"
            (Decode.string
                |> Decode.map
                    (\status ->
                        case status of
                            "idle" ->
                                Idle

                            "running" ->
                                Running

                            "waiting_ui" ->
                                WaitingUi

                            "ended" ->
                                Ended

                            _ ->
                                Offline
                    )
            )
        )


agentStatusDecoder : Decoder AgentStatus
agentStatusDecoder =
    Decode.string
        |> Decode.map
            (\status ->
                case status of
                    "queued" ->
                        AgentQueued

                    "running" ->
                        AgentRunning

                    "completed" ->
                        AgentCompleted

                    "failed" ->
                        AgentFailed

                    "aborted" ->
                        AgentAborted

                    "stopped" ->
                        AgentStopped

                    _ ->
                        AgentEnded
            )


linkageDecoder : Decoder Linkage
linkageDecoder =
    Decode.string
        |> Decode.map
            (\linkage ->
                if linkage == "exact" then
                    Exact

                else
                    Inferred
            )


decodeCapabilities : Decoder SessionCapabilities
decodeCapabilities =
    Decode.map8 SessionCapabilities
        (withDefault True (Decode.field "prompt" Decode.bool))
        (withDefault True (Decode.field "steer" Decode.bool))
        (withDefault True (Decode.field "followUp" Decode.bool))
        (withDefault True (Decode.field "abort" Decode.bool))
        (withDefault True (Decode.field "compact" Decode.bool))
        (withDefault True (Decode.field "newSession" Decode.bool))
        (withDefault True (Decode.field "model" Decode.bool))
        (withDefault True (Decode.field "thinking" Decode.bool))
        |> Decode.andThen
            (\construct ->
                Decode.map3 construct
                    (withDefault False (Decode.field "research" Decode.bool))
                    (withDefault False (Decode.field "rename" Decode.bool))
                    (withDefault False (Decode.field "delete" Decode.bool))
            )


decodeUsage : Decoder Usage
decodeUsage =
    Decode.map5 Usage
        (withDefault 0 (Decode.field "input" Decode.int))
        (withDefault 0 (Decode.field "output" Decode.int))
        (withDefault 0 (Decode.field "cacheRead" Decode.int))
        (withDefault 0 (Decode.field "cacheWrite" Decode.int))
        (Decode.oneOf
            [ Decode.field "cost" Decode.float
            , Decode.field "cost" (Decode.field "total" Decode.float)
            , Decode.succeed 0
            ]
        )


{-| Only a JSON reply whose `durable` field is true marks a durable server.
-}
decodeDurable : String -> Bool
decodeDurable body =
    Decode.decodeString (Decode.field "durable" Decode.bool) body
        |> Result.withDefault False


{-| Decode a live tool state.
-}
decodeToolState : Decoder ToolState
decodeToolState =
    Decode.map6 ToolState
        (Decode.field "toolCallId" Decode.string)
        (Decode.field "toolName" Decode.string)
        (Decode.field "status" toolStatusDecoder)
        (Decode.maybe (Decode.field "partial" Decode.string))
        (withDefault 0 (Decode.field "startedAt" Decode.float))
        (Decode.maybe (Decode.field "durationMs" Decode.int))


toolStatusDecoder : Decoder ToolStatus
toolStatusDecoder =
    Decode.string
        |> Decode.map
            (\status ->
                if status == "running" then
                    ToolRunning

                else if status == "error" then
                    ToolError

                else
                    ToolDone
            )


{-| Decode one persisted task record, defaulting fields that pi-tasks adds later.
-}
decodeTask : Decoder Task
decodeTask =
    Decode.map8
        (\id subject description status activeForm owner blocks blockedBy ->
            \createdAt updatedAt ->
                { id = id
                , subject = subject
                , description = description
                , status = status
                , activeForm = activeForm
                , owner = owner
                , blocks = blocks
                , blockedBy = blockedBy
                , createdAt = createdAt
                , updatedAt = updatedAt
                }
        )
        (Decode.field "id" Decode.string)
        (withDefault "" (Decode.field "subject" Decode.string))
        (withDefault "" (Decode.field "description" Decode.string))
        (withDefault TaskPending (Decode.field "status" taskStatusDecoder))
        (Decode.maybe (Decode.field "activeForm" Decode.string))
        (Decode.maybe (Decode.field "owner" Decode.string))
        (optionalList "blocks" Decode.string)
        (optionalList "blockedBy" Decode.string)
        |> Decode.andThen
            (\construct ->
                Decode.map2 construct
                    (Decode.maybe (Decode.field "createdAt" Decode.float))
                    (Decode.maybe (Decode.field "updatedAt" Decode.float))
            )


taskStatusDecoder : Decoder TaskStatus
taskStatusDecoder =
    Decode.string
        |> Decode.map
            (\status ->
                case status of
                    "in_progress" ->
                        TaskInProgress

                    "completed" ->
                        TaskCompleted

                    _ ->
                        TaskPending
            )


{-| An item with a status this page does not know is skipped, never shown as pending.
-}
decodeQueueList : Decoder (List QueueItem)
decodeQueueList =
    Decode.list (Decode.maybe decodeQueueItem)
        |> Decode.map (List.filterMap identity)


decodeQueueItem : Decoder QueueItem
decodeQueueItem =
    Decode.map8
        (\id messageText mode order status createdAt updatedAt errorText ->
            { id = id
            , text = messageText
            , mode = mode
            , order = order
            , status = status
            , createdAt = createdAt
            , updatedAt = updatedAt
            , error = errorText
            }
        )
        (Decode.field "id" Decode.string)
        (Decode.field "text" Decode.string)
        (Decode.field "mode" queueModeDecoder)
        (withDefault 0 (Decode.field "order" Decode.int))
        (Decode.maybe (Decode.field "status" Decode.string) |> Decode.andThen queueItemStatus)
        (Decode.maybe (Decode.field "createdAt" Decode.float))
        (Decode.maybe (Decode.field "updatedAt" Decode.float))
        (Decode.maybe (Decode.field "error" Decode.string))


queueModeDecoder : Decoder QueueMode
queueModeDecoder =
    Decode.string
        |> Decode.andThen
            (\mode ->
                if mode == "steer" then
                    Decode.succeed QueueSteer

                else if mode == "followUp" then
                    Decode.succeed QueueFollowUp

                else
                    Decode.fail ("unknown queue mode: " ++ mode)
            )


queueItemStatus : Maybe String -> Decoder QueueItemStatus
queueItemStatus status =
    case status of
        Nothing ->
            Decode.succeed QueueQueued

        Just "queued" ->
            Decode.succeed QueueQueued

        Just "failed" ->
            Decode.succeed QueueFailed

        Just other ->
            Decode.fail ("unknown queue status: " ++ other)


decodeBlock : Decoder Block
decodeBlock =
    Decode.field "type" Decode.string
        |> Decode.andThen
            (\kind ->
                case kind of
                    "text" ->
                        Decode.map Text (withDefault "" (Decode.field "text" Decode.string))

                    "thinking" ->
                        Decode.map2 (\text redacted -> Thinking { text = text, redacted = redacted })
                            (withDefault "" (Decode.field "thinking" Decode.string))
                            (withDefault False (Decode.field "redacted" Decode.bool))

                    "toolCall" ->
                        Decode.map3 (\id name arguments -> ToolCall { id = id, name = name, arguments = arguments })
                            (withDefault "" (Decode.field "id" Decode.string))
                            (withDefault "" (Decode.field "name" Decode.string))
                            (withDefault (Encode.object []) (Decode.field "arguments" Decode.value))

                    "image" ->
                        Decode.map2 (\mimeType data -> Image { mimeType = mimeType, data = data })
                            (withDefault "image/png" (Decode.field "mimeType" Decode.string))
                            (withDefault "" (Decode.field "data" Decode.string))

                    _ ->
                        Decode.map UnknownBlock Decode.value
            )


contentBlocks : Decoder (List Block)
contentBlocks =
    Decode.oneOf
        [ Decode.field "content" (Decode.list decodeBlock)
        , Decode.field "content"
            (Decode.string |> Decode.map (\text -> [ Text text ]))
        , Decode.succeed []
        ]


decodeMessage : Decoder Message
decodeMessage =
    Decode.field "role" Decode.string
        |> Decode.andThen
            (\role ->
                case role of
                    "user" ->
                        Decode.map2 (\content timestamp -> UserMessage { content = content, timestamp = timestamp })
                            contentBlocks
                            timestampField

                    "assistant" ->
                        Decode.map7
                            (\content model provider usage stopReason errorMessage timestamp ->
                                AssistantMessage
                                    { content = content
                                    , model = model
                                    , provider = provider
                                    , usage = usage
                                    , stopReason = stopReason
                                    , errorMessage = errorMessage
                                    , timestamp = timestamp
                                    }
                            )
                            contentBlocks
                            (Decode.maybe (Decode.field "model" Decode.string))
                            (Decode.maybe (Decode.field "provider" Decode.string))
                            (withDefault emptyUsage (Decode.field "usage" decodeUsage))
                            (Decode.maybe (Decode.field "stopReason" Decode.string))
                            (Decode.maybe (Decode.field "errorMessage" Decode.string))
                            timestampField

                    "toolResult" ->
                        Decode.map6
                            (\toolCallId toolName content details isError timestamp ->
                                ToolResultMessage
                                    { toolCallId = toolCallId
                                    , toolName = toolName
                                    , content = content
                                    , details = details
                                    , isError = isError
                                    , timestamp = timestamp
                                    }
                            )
                            (withDefault "" (Decode.field "toolCallId" Decode.string))
                            (withDefault "" (Decode.field "toolName" Decode.string))
                            contentBlocks
                            (Decode.maybe (Decode.field "details" Decode.value))
                            (withDefault False (Decode.field "isError" Decode.bool))
                            timestampField

                    "bashExecution" ->
                        Decode.map6
                            (\cmdText output exitCode cancelled truncated timestamp ->
                                BashExecutionMessage
                                    { command = cmdText
                                    , output = output
                                    , exitCode = exitCode
                                    , cancelled = cancelled
                                    , truncated = truncated
                                    , timestamp = timestamp
                                    }
                            )
                            (withDefault "" (Decode.field "command" Decode.string))
                            (withDefault "" (Decode.field "output" Decode.string))
                            (Decode.maybe (Decode.field "exitCode" Decode.int))
                            (withDefault False (Decode.field "cancelled" Decode.bool))
                            (withDefault False (Decode.field "truncated" Decode.bool))
                            timestampField

                    "custom" ->
                        Decode.map5
                            (\customType content display details timestamp ->
                                CustomMessage
                                    { customType = customType
                                    , content = content
                                    , display = display
                                    , details = details
                                    , timestamp = timestamp
                                    }
                            )
                            (withDefault "" (Decode.field "customType" Decode.string))
                            contentBlocks
                            (withDefault True (Decode.field "display" Decode.bool))
                            (Decode.maybe (Decode.field "details" Decode.value))
                            timestampField

                    "compactionSummary" ->
                        Decode.map3
                            (\summary tokensBefore ts ->
                                CompactionSummaryMessage { summary = summary, tokensBefore = tokensBefore, timestamp = ts }
                            )
                            (withDefault "" (Decode.field "summary" Decode.string))
                            (Decode.maybe (Decode.field "tokensBefore" Decode.int))
                            timestampField

                    "branchSummary" ->
                        Decode.map2
                            (\summary ts -> BranchSummaryMessage { summary = summary, timestamp = ts })
                            (withDefault "" (Decode.field "summary" Decode.string))
                            timestampField

                    "system" ->
                        Decode.map2 (\content ts -> SystemMessage { content = content, timestamp = ts })
                            contentBlocks
                            timestampField

                    "passApproval" ->
                        Decode.oneOf
                            [ Decode.map ApprovalRecordMessage decodeApprovalRecord
                            , Decode.map (\raw -> OtherMessage { role = role, raw = raw }) Decode.value
                            ]

                    _ ->
                        Decode.map (\raw -> OtherMessage { role = role, raw = raw }) Decode.value
            )


decodeApprovalRecord : Decoder ApprovalRecord
decodeApprovalRecord =
    Decode.map4 ApprovalRecord
        (Decode.field "id" Decode.string)
        (Decode.field "scope" Decode.string)
        (Decode.field "phase" Decode.string
            |> Decode.andThen
                (\phase ->
                    case phase of
                        "pending" ->
                            Decode.map5
                                (\kind entry dir action link ->
                                    RecordPending { kind = kind, entry = entry, dir = dir, action = action, link = link }
                                )
                                (Decode.field "kind" Decode.string)
                                (Decode.field "entry" Decode.string)
                                (Decode.field "dir" Decode.string)
                                (Decode.maybe (Decode.field "action" Decode.string))
                                (Decode.field "link" Decode.string)

                        "resolved" ->
                            Decode.map RecordResolved (Decode.field "outcome" Decode.string)

                        _ ->
                            Decode.fail ("unknown approval phase: " ++ phase)
                )
        )
        timestampField


timestampField : Decoder (Maybe Int)
timestampField =
    Decode.maybe (Decode.field "timestamp" Decode.int)



-- HELPERS


withDefault : a -> Decoder a -> Decoder a
withDefault fallback decoder =
    Decode.oneOf [ decoder, Decode.succeed fallback ]


optionalList : String -> Decoder a -> Decoder (List a)
optionalList field decoder =
    withDefault [] (Decode.field field (Decode.list decoder))
