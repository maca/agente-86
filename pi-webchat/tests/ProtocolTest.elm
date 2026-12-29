module ProtocolTest exposing (suite)

import Expect
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.Protocol as Protocol
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Protocol"
        [ describe "server events" serverEventTests
        , describe "snapshots and metadata" snapshotTests
        , describe "durable responses" durableTests
        , describe "commands" commandTests
        ]


serverEventTests : List Test
serverEventTests =
    [ test "decodes sessions" <| \_ ->
        decodeEvent
            """{"t":"sessions","sessions":[{"id":"s1","name":"One"},{"id":"s2"}]}"""
            |> Expect.equal
                (Ok
                    (Protocol.Sessions
                        [ { baseMeta | name = Just "One" }
                        , meta "s2"
                        ]
                    )
                )
    , test "decodes meta" <| \_ ->
        decodeEvent
            """{"t":"meta","sessionId":"s1","meta":{"id":"s1","status":"running","controllable":false}}"""
            |> Expect.equal
                (Ok
                    (Protocol.Meta "s1"
                        { baseMeta
                            | status = Protocol.Running
                            , controllable = False
                        }
                    )
                )
    , test "decodes a message" <| \_ ->
        decodeEvent
            """{"t":"message","sessionId":"s1","message":{"role":"assistant","content":[{"type":"text","text":"hello"}]}}"""
            |> Expect.equal
                (Ok
                    (Protocol.Message "s1"
                        (assistantMessage [ Protocol.Text "hello" ])
                    )
                )
    , test "decodes a null partial" <| \_ ->
        decodeEvent
            """{"t":"partial","sessionId":"s1","message":null}"""
            |> Expect.equal (Ok (Protocol.Partial "s1" Nothing))
    , test "decodes a partial message" <| \_ ->
        decodeEvent
            """{"t":"partial","sessionId":"s1","message":{"role":"user","content":"hello"}}"""
            |> Expect.equal
                (Ok
                    (Protocol.Partial "s1"
                        (Just (userMessage [ Protocol.Text "hello" ] Nothing))
                    )
                )
    , test "decodes a text delta" <| \_ ->
        decodeEvent
            """{"t":"delta","sessionId":"s1","contentIndex":2,"kind":"text","delta":"!"}"""
            |> Expect.equal
                (Ok (Protocol.Delta "s1" 2 Protocol.TextDelta "!"))
    , test "decodes a thinking delta" <| \_ ->
        decodeEvent
            """{"t":"delta","sessionId":"s1","contentIndex":0,"kind":"thinking","delta":"why"}"""
            |> Expect.equal
                (Ok (Protocol.Delta "s1" 0 Protocol.ThinkingDelta "why"))
    , test "decodes a tool" <| \_ ->
        decodeEvent
            """{"t":"tool","sessionId":"s1","tool":{"toolCallId":"call-1","toolName":"bash","status":"running","partial":"working","startedAt":12.5,"durationMs":4}}"""
            |> Expect.equal
                (Ok
                    (Protocol.Tool "s1"
                        { baseTool
                            | partial = Just "working"
                            , startedAt = 12.5
                            , durationMs = Just 4
                        }
                    )
                )
    , test "decodes a task snapshot event" <| \_ ->
        decodeEvent
            """{"t":"tasks","sessionId":"s1","tasks":[{"id":"1","subject":"Ship drawer","status":"in_progress","activeForm":"Shipping","owner":"agent-1","blockedBy":["0"],"blocks":["2"]}]}"""
            |> Expect.equal
                (Ok
                    (Protocol.Tasks "s1"
                        [ { baseTask
                            | subject = "Ship drawer"
                            , status = Protocol.TaskInProgress
                            , activeForm = Just "Shipping"
                            , owner = Just "agent-1"
                            , blockedBy = [ "0" ]
                            , blocks = [ "2" ]
                          }
                        ]
                    )
                )
    , test "decodes a task record with defaults" <| \_ ->
        Decode.decodeString Protocol.decodeTask
            """{"id":"2","status":"completed"}"""
            |> Expect.equal
                (Ok
                    { baseTask
                        | id = "2"
                        , subject = ""
                        , status = Protocol.TaskCompleted
                    }
                )
    , test "decodes a queue event with multiline content and a failed send" <| \_ ->
        decodeEvent
            "{\"t\":\"queue\",\"sessionId\":\"s1\",\"queue\":[{\"id\":\"q-1\",\"text\":\"line one\\nline two\",\"mode\":\"followUp\",\"order\":2,\"status\":\"failed\",\"error\":null}]}"
            |> Expect.equal
                (Ok
                    (Protocol.Queue "s1"
                        [ { baseQueueItem
                            | id = "q-1"
                            , text = "line one\nline two"
                            , mode = Protocol.QueueFollowUp
                            , order = 2
                            , status = Protocol.QueueFailed
                          }
                        ]
                    )
                )
    , test "queue items with a status this page does not know are skipped, not shown as pending" <| \_ ->
        decodeEvent
            "{\"t\":\"queue\",\"sessionId\":\"s1\",\"queue\":[{\"id\":\"q-1\",\"text\":\"stale\",\"mode\":\"steer\",\"status\":\"cancelled\"},{\"id\":\"q-2\",\"text\":\"pending\",\"mode\":\"steer\"}]}"
            |> Result.map
                (\event ->
                    case event of
                        Protocol.Queue _ items ->
                            List.map (\item -> ( item.text, item.status )) items

                        _ ->
                            []
                )
            |> Expect.equal (Ok [ ( "pending", Protocol.QueueQueued ) ])
    , test "decodes an info notice" <| \_ ->
        decodeEvent
            """{"t":"notice","sessionId":"s1","level":"info","text":"hello"}"""
            |> Expect.equal (Ok (Protocol.Notice "s1" Protocol.NoticeInfo "hello"))
    , test "decodes a warning notice" <| \_ ->
        decodeEvent
            """{"t":"notice","sessionId":"s1","level":"warning","text":"careful"}"""
            |> Expect.equal (Ok (Protocol.Notice "s1" Protocol.NoticeWarning "careful"))
    , test "decodes an error notice" <| \_ ->
        decodeEvent
            """{"t":"notice","sessionId":"s1","level":"error","text":"failed"}"""
            |> Expect.equal (Ok (Protocol.Notice "s1" Protocol.NoticeError "failed"))
    , test "decodes removed" <| \_ ->
        decodeEvent
            """{"t":"removed","sessionId":"s1"}"""
            |> Expect.equal (Ok (Protocol.Removed "s1"))
    , test "ignores unknown event types" <| \_ ->
        decodeEvent
            """{"t":"future","sessionId":"s1"}"""
            |> Expect.equal (Ok Protocol.Ignored)
    ]


snapshotTests : List Test
snapshotTests =
    [ test "decodes approval history records, and keeps a malformed one as raw" <| \_ ->
        decodeSnapshot
            """{"meta":{"id":"s1"},"messages":[{"role":"passApproval","phase":"pending","id":"a1","scope":"34fdcbbf04dc","kind":"cold","entry":"pi/x","dir":"/w","link":"process","timestamp":5},{"role":"passApproval","phase":"resolved","id":"a1","scope":"34fdcbbf04dc","outcome":"unlocked"},{"role":"passApproval","phase":"other","id":"a1","scope":"s"}]}"""
            |> Result.map
                (.messages
                    >> List.map
                        (\message ->
                            case message of
                                Protocol.ApprovalRecordMessage record ->
                                    Just record

                                _ ->
                                    Nothing
                        )
                )
            |> Expect.equal
                (Ok
                    [ Just { id = "a1", scope = "34fdcbbf04dc", phase = Protocol.RecordPending { kind = "cold", entry = "pi/x", dir = "/w", action = Nothing, link = "process" }, timestamp = Just 5 }
                    , Just { id = "a1", scope = "34fdcbbf04dc", phase = Protocol.RecordResolved "unlocked", timestamp = Nothing }
                    , Nothing
                    ]
                )
    , test "decodes a complete snapshot" <| \_ ->
        decodeSnapshot
            """{"meta":{"id":"s1","name":"One"},"messages":[{"role":"user","content":[{"type":"text","text":"hello"}],"timestamp":123}],"partial":{"role":"assistant","content":[{"type":"text","text":"partial"}]},"tools":[{"toolCallId":"call-1","toolName":"bash","status":"done","startedAt":12.5}],"tasks":[{"id":"1","subject":"Task","status":"pending"}]}"""
            |> Expect.equal
                (Ok
                    { meta = { baseMeta | name = Just "One" }
                    , messages =
                        [ userMessage [ Protocol.Text "hello" ] (Just 123) ]
                    , partial =
                        Just (assistantMessage [ Protocol.Text "partial" ])
                    , tools =
                        [ { baseTool
                            | status = Protocol.ToolDone
                            , startedAt = 12.5
                            }
                        ]
                    , tasks =
                        [ { baseTask | subject = "Task" } ]
                    , queue = []
                    , seq = 0
                    }
                )
    , test "defaults omitted snapshot fields" <| \_ ->
        decodeSnapshot
            """{"meta":{"id":"s1"}}"""
            |> Expect.equal
                (Ok
                    { meta = meta "s1"
                    , messages = []
                    , partial = Nothing
                    , tools = []
                    , tasks = []
                    , queue = []
                    , seq = 0
                    }
                )
    , test "decodes queued messages from a snapshot" <| \_ ->
        decodeSnapshot
            """{"meta":{"id":"s1"},"queue":[{"id":"q-1","text":"queued steer","mode":"steer","order":1,"status":"queued"},{"id":"q-2","text":"queued follow-up","mode":"followUp","order":2}]}"""
            |> Expect.equal
                (Ok
                    { meta = meta "s1"
                    , messages = []
                    , partial = Nothing
                    , tools = []
                    , tasks = []
                    , queue =
                        [ { baseQueueItem | id = "q-1", text = "queued steer", mode = Protocol.QueueSteer, order = 1 }
                        , { baseQueueItem | id = "q-2", text = "queued follow-up", mode = Protocol.QueueFollowUp, order = 2 }
                        ]
                    , seq = 0
                    }
                )
    , test "decodes session metadata with only id" <| \_ ->
        Decode.decodeString Protocol.decodeSessionMeta
            """{"id":"s1"}"""
            |> Expect.equal (Ok (meta "s1"))
    , test "decodes numeric usage cost" <| \_ ->
        Decode.decodeString Protocol.decodeSessionMeta
            """{"id":"s1","usage":{"cost":1.5}}"""
            |> Expect.equal
                (Ok
                    { baseMeta
                        | usage = { baseUsage | cost = 1.5 }
                    }
                )
    , test "decodes object usage cost" <| \_ ->
        Decode.decodeString Protocol.decodeSessionMeta
            """{"id":"s1","usage":{"cost":{"total":2.5}}}"""
            |> Expect.equal
                (Ok
                    { baseMeta
                        | usage = { baseUsage | cost = 2.5 }
                    }
                )
    ]


durableTests : List Test
durableTests =
    [ test "marks only a JSON durable=true reply as durable" <| \_ ->
        [ Protocol.decodeDurable """{"durable":true,"name":"documents"}"""
        , Protocol.decodeDurable """{"durable":false}"""
        , Protocol.decodeDurable """{"durable":"true"}"""
        , Protocol.decodeDurable "<!doctype html>"
        , Protocol.decodeDurable ""
        , Protocol.decodeDurable "404 Not Found"
        ]
            |> Expect.equal [ True, False, False, False, False, False ]
    , test "decodes optional research metadata and durable capabilities when present" <| \_ ->
        let
            defaults =
                Protocol.defaultCapabilities

            durableCapabilities =
                { defaults
                    | research = True
                    , rename = True
                    , delete = True
                }
        in
        Decode.decodeString Protocol.decodeSessionMeta
            """{"id":"s1","research":true,"capabilities":{"research":true,"rename":true,"delete":true}}"""
            |> Expect.equal
                (Ok
                    { baseMeta
                        | research = Just True
                        , capabilities = durableCapabilities
                    }
                )
    , test "keeps durable metadata and capabilities off when absent" <| \_ ->
        Decode.decodeString Protocol.decodeSessionMeta
            """{"id":"s1","capabilities":{"prompt":true,"steer":true,"followUp":true,"abort":true,"compact":true,"newSession":true,"model":true,"thinking":true}}"""
            |> Expect.equal (Ok (meta "s1"))
    ]


commandTests : List Test
commandTests =
    [ test "encodes prompt with mode" <| \_ ->
        encodedCommand (Protocol.Prompt "hello" (Just "steer"))
            |> Expect.equal """{"sessionId":"s1","action":"prompt","text":"hello","mode":"steer"}"""
    , test "encodes prompt without mode" <| \_ ->
        encodedCommand (Protocol.Prompt "hello" Nothing)
            |> Expect.equal """{"sessionId":"s1","action":"prompt","text":"hello"}"""
    , test "encodes abort" <| \_ ->
        encodedCommand Protocol.Abort
            |> Expect.equal """{"sessionId":"s1","action":"abort"}"""
    , test "encodes clearQueue" <| \_ ->
        encodedCommand Protocol.ClearQueue
            |> Expect.equal """{"sessionId":"s1","action":"clearQueue"}"""
    , test "encodes compact with focus" <| \_ ->
        encodedCommand (Protocol.Compact (Just "focus"))
            |> Expect.equal """{"sessionId":"s1","action":"compact","text":"focus"}"""
    , test "encodes compact without focus" <| \_ ->
        encodedCommand (Protocol.Compact Nothing)
            |> Expect.equal """{"sessionId":"s1","action":"compact"}"""
    , test "encodes new" <| \_ ->
        encodedCommand Protocol.New
            |> Expect.equal """{"sessionId":"s1","action":"new"}"""
    , test "encodes model" <| \_ ->
        encodedCommand (Protocol.SetModel "provider/model")
            |> Expect.equal """{"sessionId":"s1","action":"model","model":"provider/model"}"""
    , test "encodes thinking" <| \_ ->
        encodedCommand (Protocol.SetThinking "high")
            |> Expect.equal """{"sessionId":"s1","action":"thinking","level":"high"}"""
    ]


decodeEvent : String -> Result String Protocol.ServerEvent
decodeEvent json =
    Decode.decodeString Decode.value json
        |> Result.mapError Decode.errorToString
        |> Result.andThen Protocol.decodeServerEvent


decodeSnapshot : String -> Result String Protocol.Snapshot
decodeSnapshot json =
    Decode.decodeString Decode.value json
        |> Result.mapError Decode.errorToString
        |> Result.andThen Protocol.decodeSnapshot


baseUsage : Protocol.Usage
baseUsage =
    Protocol.emptyUsage


baseMeta : Protocol.SessionMeta
baseMeta =
    meta "s1"


meta : String -> Protocol.SessionMeta
meta sessionId =
    { id = sessionId
    , name = Nothing
    , cwd = Nothing
    , model = Nothing
    , models = []
    , thinkingLevel = Nothing
    , thinkingLevels = []
    , research = Nothing
    , status = Protocol.Offline
    , controllable = True
    , capabilities = Protocol.defaultCapabilities
    , usage = Protocol.emptyUsage
    , contextPercent = Nothing
    , compacting = False
    , pid = Nothing
    , parentId = Nothing
    , forkedFrom = Nothing
    , agentId = Nothing
    , agentType = Nothing
    , agentDescription = Nothing
    , agentStatus = Nothing
    , depth = Nothing
    , linkage = Nothing
    , order = Nothing
    , createdAt = Nothing
    , startedAt = Nothing
    , completedAt = Nothing
    , updatedAt = 0
    }


assistantMessage : List Protocol.Block -> Protocol.Message
assistantMessage content =
    Protocol.AssistantMessage
        { content = content
        , model = Nothing
        , provider = Nothing
        , usage = Protocol.emptyUsage
        , stopReason = Nothing
        , errorMessage = Nothing
        , timestamp = Nothing
        }


userMessage : List Protocol.Block -> Maybe Int -> Protocol.Message
userMessage content timestamp =
    Protocol.UserMessage
        { content = content
        , timestamp = timestamp
        }


baseTask : Protocol.Task
baseTask =
    { id = "1"
    , subject = "Task"
    , description = ""
    , status = Protocol.TaskPending
    , activeForm = Nothing
    , owner = Nothing
    , blocks = []
    , blockedBy = []
    , createdAt = Nothing
    , updatedAt = Nothing
    }


baseTool : Protocol.ToolState
baseTool =
    toolState "call-1"


toolState : String -> Protocol.ToolState
toolState toolCallId =
    { toolCallId = toolCallId
    , toolName = "bash"
    , status = Protocol.ToolRunning
    , partial = Nothing
    , startedAt = 0
    , durationMs = Nothing
    }


baseQueueItem : Protocol.QueueItem
baseQueueItem =
    { id = "q-1"
    , text = "queued"
    , mode = Protocol.QueueSteer
    , order = 1
    , status = Protocol.QueueQueued
    , createdAt = Nothing
    , updatedAt = Nothing
    , error = Nothing
    }


encodedCommand : Protocol.CommandAction -> String
encodedCommand action =
    Protocol.command "s1" action
        |> Protocol.encodeCommand
        |> Encode.encode 0
