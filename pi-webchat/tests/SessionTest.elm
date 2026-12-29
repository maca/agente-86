module SessionTest exposing (suite)

import Expect
import PiWebchat.Protocol as Protocol
import PiWebchat.Session as Session
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Session"
        [ describe "snapshot and metadata" snapshotTests
        , describe "server events" eventTests
        , describe "deltas" deltaTests
        , describe "tools" toolTests
        ]


snapshotTests : List Test
snapshotTests =
    [ test "fromSnapshot exposes all snapshot fields" <| \_ ->
        let
            snapshot =
                { emptySnapshot
                    | meta = { baseMeta | name = Just "One" }
                    , messages = [ userMessage [ Protocol.Text "hello" ] Nothing ]
                    , partial = Just (assistantMessage [ Protocol.Text "working" ])
                    , tools = [ toolState "call-1" ]
                    , tasks = [ baseTask ]
                    , queue = [ baseQueueItem ]
                }
            state =
                Session.fromSnapshot snapshot
        in
        Expect.all
            [ \current -> Expect.equal "s1" (Session.id current)
            , \current -> Expect.equal snapshot.meta (Session.meta current)
            , \current -> Expect.equal snapshot.messages (Session.messages current)
            , \current -> Expect.equal snapshot.partial (Session.partial current)
            , \current -> Expect.equal snapshot.tools (Session.tools current)
            , \current -> Expect.equal snapshot.tasks (Session.tasks current)
            , \current -> Expect.equal snapshot.queue (Session.queue current)
            ]
            state
    , test "setMeta replaces metadata" <| \_ ->
        let
            updated =
                { baseMeta
                    | name = Just "renamed"
                    , status = Protocol.Running
                }
            actual =
                Session.setMeta updated emptySession
        in
        Expect.equal updated (Session.meta actual)
    ]


eventTests : List Test
eventTests =
    [ test "sessions replaces matching metadata" <| \_ ->
        let
            updated =
                { baseMeta | name = Just "updated" }
            actual =
                Session.apply (Protocol.Sessions [ meta "other", updated ]) emptySession
        in
        Expect.equal updated (Session.meta actual)
    , test "meta replaces matching metadata" <| \_ ->
        let
            updated =
                { baseMeta | status = Protocol.Running }
            actual =
                Session.apply (Protocol.Meta "s1" updated) emptySession
        in
        Expect.equal updated (Session.meta actual)
    , test "committed assistant appends and clears partial" <| \_ ->
        let
            original =
                userMessage [ Protocol.Text "before" ] Nothing
            committed =
                assistantMessage [ Protocol.Text "after" ]
            initial =
                Session.fromSnapshot
                    { emptySnapshot
                        | messages = [ original ]
                        , partial = Just (assistantMessage [ Protocol.Text "working" ])
                    }
            actual =
                Session.apply (Protocol.Message "s1" committed) initial
        in
        Expect.all
            [ \current -> Expect.equal [ original, committed ] (Session.messages current)
            , \current -> Expect.equal Nothing (Session.partial current)
            ]
            actual
    , test "other committed messages preserve partial" <| \_ ->
        let
            original =
                userMessage [ Protocol.Text "before" ] Nothing
            partialMessage =
                assistantMessage [ Protocol.Text "working" ]
            initial =
                Session.fromSnapshot
                    { emptySnapshot | partial = Just partialMessage }
            actual =
                Session.apply (Protocol.Message "s1" original) initial
        in
        Expect.all
            [ \current -> Expect.equal [ original ] (Session.messages current)
            , \current -> Expect.equal (Just partialMessage) (Session.partial current)
            ]
            actual
    , test "partial replaces the current partial" <| \_ ->
        let
            replacement =
                userMessage [ Protocol.Text "replacement" ] Nothing
            actual =
                Session.apply (Protocol.Partial "s1" (Just replacement)) emptySession
        in
        Expect.equal (Just replacement) (Session.partial actual)
    , test "partial clears the current partial" <| \_ ->
        let
            initial =
                Session.fromSnapshot
                    { emptySnapshot
                        | partial = Just (assistantMessage [ Protocol.Text "working" ])
                    }
            actual =
                Session.apply (Protocol.Partial "s1" Nothing) initial
        in
        Expect.equal Nothing (Session.partial actual)
    , test "tasks event replaces the matching session task list" <| \_ ->
        let
            updated =
                [ { baseTask | status = Protocol.TaskCompleted }, { baseTask | id = "2", subject = "Next" } ]
            actual =
                Session.apply (Protocol.Tasks "s1" updated) emptySession
        in
        Expect.equal updated (Session.tasks actual)
    , test "tasks event for another session is ignored" <| \_ ->
        let
            initial =
                Session.fromSnapshot { emptySnapshot | tasks = [ baseTask ] }
            actual =
                Session.apply (Protocol.Tasks "other" [ { baseTask | id = "9" } ]) initial
        in
        Expect.equal [ baseTask ] (Session.tasks actual)
    , test "queue event replaces the matching session queue" <| \_ ->
        let
            updated =
                [ { baseQueueItem
                    | id = "q-2"
                    , text = "line one\nline two"
                    , mode = Protocol.QueueFollowUp
                    , status = Protocol.QueueFailed
                  }
                ]
            actual =
                Session.apply (Protocol.Queue "s1" updated) emptySession
        in
        Expect.equal updated (Session.queue actual)
    , test "queue events for another session are ignored" <| \_ ->
        let
            initial =
                Session.fromSnapshot { emptySnapshot | queue = [ baseQueueItem ] }
            actual =
                Session.apply (Protocol.Queue "other" [ { baseQueueItem | id = "q-9" } ]) initial
        in
        Expect.equal [ baseQueueItem ] (Session.queue actual)
    , test "tool result removes the matching tool" <| \_ ->
        let
            first =
                toolState "call-1"
            second =
                toolState "call-2"
            result =
                toolResultMessage "call-1"
            initial =
                Session.fromSnapshot
                    { emptySnapshot | tools = [ first, second ] }
            actual =
                Session.apply (Protocol.Message "s1" result) initial
        in
        Expect.all
            [ \current -> Expect.equal [ result ] (Session.messages current)
            , \current -> Expect.equal [ second ] (Session.tools current)
            , \current -> Expect.equal Nothing (Session.toolFor "call-1" current)
            , \current -> Expect.equal (Just second) (Session.toolFor "call-2" current)
            ]
            actual
    , test "ignores other sessions and non-mutating events" <| \_ ->
        let
            events =
                [ Protocol.Sessions [ meta "other" ]
                , Protocol.Meta "other" (meta "other")
                , Protocol.Message "other" (userMessage [] Nothing)
                , Protocol.Partial "other" (Just (assistantMessage []))
                , Protocol.Delta "other" 0 Protocol.TextDelta "no"
                , Protocol.Tool "other" (toolState "other")
                , Protocol.Tasks "other" [ baseTask ]
                , Protocol.Notice "other" Protocol.NoticeInfo "no"
                , Protocol.Removed "other"
                , Protocol.Notice "s1" Protocol.NoticeError "ignored"
                , Protocol.Removed "s1"
                , Protocol.Ignored
                ]
            actual =
                List.foldl Session.apply emptySession events
        in
        Expect.equal emptySession actual
    ]


deltaTests : List Test
deltaTests =
    [ test "appends to an existing text block" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.TextDelta "lo")
                    (partialState [ Protocol.Text "hel" ])
        in
        Expect.equal
            (Just (assistantMessage [ Protocol.Text "hello" ]))
            (Session.partial actual)
    , test "appends to thinking and clears redacted" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.ThinkingDelta "?")
                    (partialState
                        [ Protocol.Thinking { text = "why", redacted = True } ]
                    )
        in
        Expect.equal
            (Just
                (assistantMessage
                    [ Protocol.Thinking { text = "why?", redacted = False } ]
                )
            )
            (Session.partial actual)
    , test "creates a text block in empty content" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.TextDelta "hello")
                    (partialState [])
        in
        Expect.equal
            (Just (assistantMessage [ Protocol.Text "hello" ]))
            (Session.partial actual)
    , test "creates a thinking block in empty content" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.ThinkingDelta "why")
                    (partialState [])
        in
        Expect.equal
            (Just
                (assistantMessage
                    [ Protocol.Thinking { text = "why", redacted = False } ]
                )
            )
            (Session.partial actual)
    , test "appends a new block at the content length" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 1 Protocol.TextDelta "two")
                    (partialState [ Protocol.Text "one" ])
        in
        Expect.equal
            (Just (assistantMessage [ Protocol.Text "one", Protocol.Text "two" ]))
            (Session.partial actual)
    , test "ignores delta without a partial" <| \_ ->
        let
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.TextDelta "no")
                    emptySession
        in
        Expect.equal emptySession actual
    , test "ignores delta beyond the content length" <| \_ ->
        let
            initial =
                partialState [ Protocol.Text "one" ]
            actual =
                Session.apply
                    (Protocol.Delta "s1" 2 Protocol.TextDelta "no")
                    initial
        in
        Expect.equal (Session.partial initial) (Session.partial actual)
    , test "ignores delta with the wrong block kind" <| \_ ->
        let
            initial =
                partialState [ Protocol.Text "one" ]
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.ThinkingDelta "no")
                    initial
        in
        Expect.equal (Session.partial initial) (Session.partial actual)
    , test "ignores delta for a non-assistant partial" <| \_ ->
        let
            initial =
                Session.fromSnapshot
                    { emptySnapshot
                        | partial = Just (userMessage [ Protocol.Text "one" ] Nothing)
                    }
            actual =
                Session.apply
                    (Protocol.Delta "s1" 0 Protocol.TextDelta "no")
                    initial
        in
        Expect.equal (Session.partial initial) (Session.partial actual)
    ]


toolTests : List Test
toolTests =
    [ test "upserts tools and finds them by call id" <| \_ ->
        let
            original =
                toolState "call-1"
            updated =
                { original
                    | status = Protocol.ToolDone
                    , partial = Just "done"
                }
            added =
                toolState "call-2"
            initial =
                Session.fromSnapshot
                    { emptySnapshot | tools = [ original ] }
            afterUpdate =
                Session.apply (Protocol.Tool "s1" updated) initial
            actual =
                Session.apply (Protocol.Tool "s1" added) afterUpdate
        in
        Expect.all
            [ \current -> Expect.equal [ updated, added ] (Session.tools current)
            , \current -> Expect.equal (Just updated) (Session.toolFor "call-1" current)
            , \current -> Expect.equal (Just added) (Session.toolFor "call-2" current)
            , \current -> Expect.equal Nothing (Session.toolFor "missing" current)
            ]
            actual
    ]


emptySnapshot : Protocol.Snapshot
emptySnapshot =
    { meta = meta "s1"
    , messages = []
    , partial = Nothing
    , tools = []
    , tasks = []
    , queue = []
    , seq = 0
    }


emptySession : Session.Session
emptySession =
    Session.fromSnapshot emptySnapshot


partialState : List Protocol.Block -> Session.Session
partialState content =
    Session.fromSnapshot
        { emptySnapshot | partial = Just (assistantMessage content) }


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


toolResultMessage : String -> Protocol.Message
toolResultMessage toolCallId =
    Protocol.ToolResultMessage
        { toolCallId = toolCallId
        , toolName = "bash"
        , content = [ Protocol.Text "done" ]
        , details = Nothing
        , isError = False
        , timestamp = Nothing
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


toolState : String -> Protocol.ToolState
toolState toolCallId =
    { toolCallId = toolCallId
    , toolName = "bash"
    , status = Protocol.ToolRunning
    , partial = Nothing
    , startedAt = 0
    , durationMs = Nothing
    }
