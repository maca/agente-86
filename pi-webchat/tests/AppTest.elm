module AppTest exposing (suite)

import Expect
import Html.Attributes as Attr
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.App as App
import PiWebchat.Composer as Composer
import PiWebchat.Protocol as Protocol
import PiWebchat.Session as Session
import PiWebchat.Tasks as Tasks
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "App drawer and snapshot sequencing"
        [ describe "session tree" treeTests
        , describe "selection and capabilities" selectionTests
        , describe "event ordering" orderingTests
        , describe "queued messages" queueTests
        , describe "approvals in the feed" approvalFeedTests
        , describe "durable chats" durableTests
        , describe "phone chrome" phoneChromeTests
        ]


approvalFeedTests : List Test
approvalFeedTests =
    [ test "prompts sit in the transcript by time, records by place, and pending ones elsewhere are pointed at" <| \_ ->
        let
            model =
                sessionsModel
                    |> snapshotLoaded "root"
                        """{"meta":{"id":"root","name":"Main session","status":"running"},"messages":[
                          {"role":"user","content":"first","timestamp":1000},
                          {"role":"passApproval","phase":"pending","id":"old","scope":"34fdcbbf04dc","kind":"approval","entry":"pi/old","dir":"/w","link":"process","timestamp":1500},
                          {"role":"passApproval","phase":"resolved","id":"old","scope":"34fdcbbf04dc","outcome":"denied","timestamp":1600},
                          {"role":"user","content":"second","timestamp":3000}]}"""
                    |> sendEvent
                        """{"t":"approvals","approvals":[
                          {"id":"live","kind":"approval","scope":"34fdcbbf04dc","dir":"/w","entry":"pi/live","params":[{"label":"action","value":"read"}],"expiresAt":9000,"createdAt":2000,"targets":[{"session":"root","link":"process"}]},
                          {"id":"other","kind":"approval","scope":"34fdcbbf04dc","dir":"/w","entry":"pi/other","params":[{"label":"action","value":"read"}],"expiresAt":9000,"createdAt":2500,"targets":[{"session":"child","link":"process"}]}]}"""

            feed =
                App.view model
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "messages" ]
                    |> Query.children []
        in
        Expect.all
            [ \_ -> feed |> Query.index 0 |> Query.has [ Selector.text "first" ]
            , \_ -> feed |> Query.index 1 |> Query.has [ Selector.class "approval-record", Selector.text "Denied" ]
            , \_ -> feed |> Query.index 3 |> Query.has [ Selector.id "approval-card-live" ]
            , \_ -> feed |> Query.index 4 |> Query.has [ Selector.text "second" ]
            , \_ -> App.view model |> Query.fromHtml |> Query.hasNot [ Selector.id "approval-card-other" ]
            , \_ -> App.view model |> Query.fromHtml |> Query.find [ Selector.class "approval-elsewhere" ] |> Event.simulate Event.click |> Event.expect (App.SelectSession "child")
            , \_ -> App.view model |> Query.fromHtml |> Query.find [ Selector.class "approval-jump" ] |> Event.simulate Event.click |> Event.expect (App.JumpTo "approval-card-live")
            , \_ -> App.view model |> Query.fromHtml |> Query.find [ Selector.class "phone-approval" ] |> Event.simulate Event.click |> Event.expect (App.JumpTo "approval-card-live")
            , \_ -> App.view model |> Query.fromHtml |> Query.findAll [ Selector.class "session-item-approvals" ] |> Query.count (Expect.equal 2)
            , \_ -> App.view model |> Query.fromHtml |> Query.find [ Selector.class "approval-badge" ] |> Query.has [ Selector.text "1" ]
            ]
            ()
    ]


phoneChromeTests : List Test
phoneChromeTests =
    [ test "the hamburger controls an inaccessible-when-closed session dialog" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootSnapshotJson sessionsModel

            opened =
                Tuple.first (App.update App.ToggleDrawer loaded)
        in
        Expect.all
            [ \_ ->
                App.view loaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "brand-sessions" ]
                    |> Query.has
                        [ Selector.attribute (Attr.attribute "aria-label" "Open sessions menu")
                        , Selector.attribute (Attr.attribute "aria-expanded" "false")
                        , Selector.attribute (Attr.attribute "aria-controls" "sessions-drawer")
                        ]
            , \_ ->
                App.view loaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.id "sessions-drawer" ]
                    |> Query.has
                        [ Selector.attribute (Attr.attribute "aria-hidden" "true")
                        , Selector.attribute (Attr.attribute "inert" "")
                        ]
            , \_ ->
                App.view opened
                    |> Query.fromHtml
                    |> Query.find [ Selector.id "sessions-drawer" ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-hidden" "false") ]
            , \_ ->
                App.view opened
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "brand-sessions" ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-label" "Close sessions menu") ]
            ]
            ()
    , test "drawer actions keep their order and session details stay with them" <| \_ ->
        let
            html =
                snapshotLoaded "root" rootSnapshotJson sessionsModel
                    |> App.view
                    |> Query.fromHtml

            actions =
                html
                    |> Query.find [ Selector.class "drawer-actions" ]
                    |> Query.children []
        in
        Expect.all
            [ \_ -> actions |> Query.index 0 |> Query.has [ Selector.text "Tasks" ]
            , \_ -> actions |> Query.index 1 |> Query.has [ Selector.text "Show thinking" ]
            , \_ -> actions |> Query.index 2 |> Query.has [ Selector.text "Show tool output" ]
            , \_ -> actions |> Query.index 3 |> Query.has [ Selector.text "Compact" ]
            , \_ ->
                html
                    |> Query.find [ Selector.class "drawer-session-details" ]
                    |> Query.has [ Selector.text "Session details", Selector.text "Tokens", Selector.text "Cost", Selector.text "Context" ]
            , \_ -> html |> Query.find [ Selector.class "phone-status" ] |> Query.has [ Selector.text "●", Selector.text "running" ]
            ]
            ()
    , test "Back closes sessions and tasks without changing the selection" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootSnapshotJson sessionsModel

            sessionsOpen =
                Tuple.first (App.update App.ToggleDrawer loaded)

            sessionsClosed =
                Tuple.first (App.update (App.OverlayBack "sessions") sessionsOpen)

            tasksOpen =
                Tuple.first (App.update (App.TasksMsg Tasks.ToggleDrawer) sessionsOpen)

            tasksClosed =
                Tuple.first (App.update (App.OverlayBack "tasks") tasksOpen)
        in
        Expect.all
            [ \_ -> Expect.equal False sessionsClosed.drawerOpen
            , \_ -> Expect.equal False (Tasks.isOpen tasksClosed.taskDrawer)
            , \_ -> Expect.equal (Just "root") (Maybe.map Session.id tasksClosed.current)
            ]
            ()
    , test "the phone parent control selects the parent session" <| \_ ->
        let
            loadedRoot =
                snapshotLoaded "root" rootSnapshotJson sessionsModel

            selecting =
                Tuple.first (App.update (App.SelectSession "child") loadedRoot)

            selected =
                snapshotLoaded "child" childSnapshotJson selecting
        in
        App.view selected
            |> Query.fromHtml
            |> Query.find [ Selector.class "phone-parent-back" ]
            |> Event.simulate Event.click
            |> Event.expect (App.SelectSession "root")
    ]


durableTests : List Test
durableTests =
    [ test "classic sessions hide durable and optional chat controls" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootSnapshotJson sessionsModel
        in
        Expect.all
            [ \query -> query |> Query.hasNot [ Selector.class "drawer-new-chat" ]
            , \query -> query |> Query.hasNot [ Selector.class "composer-research" ]
            , \query -> query |> Query.hasNot [ Selector.class "session-rename" ]
            , \query -> query |> Query.hasNot [ Selector.class "session-delete" ]
            ]
            (App.view loaded |> Query.fromHtml)
    , test "a durable new chat is selected once its id appears in the session list" <| \_ ->
        let
            durable =
                Tuple.first (App.update (App.DurableChecked True) sessionsModel)

            loaded =
                snapshotLoaded "root" rootSnapshotJson durable

            ( creating, _ ) =
                App.update App.NewChat loaded

            pending =
                Tuple.first (App.update (App.ChatCreated (Ok "new-chat")) creating)

            appeared =
                sendEvent durableNewChatSessionsJson pending
        in
        Expect.all
            [ \_ -> App.view loaded |> Query.fromHtml |> Query.find [ Selector.class "drawer-new-chat" ] |> Query.has [ Selector.text "New chat" ]
            , \_ -> App.view loaded |> Query.fromHtml |> Query.find [ Selector.class "drawer-new-chat" ] |> Event.simulate Event.click |> Event.expect App.NewChat
            , \_ -> Expect.equal True creating.creatingChat
            , \_ -> Expect.equal (Just "new-chat") pending.pendingChat
            , \_ -> Expect.equal (Just "new-chat") appeared.loadingSession
            , \_ -> Expect.equal Nothing appeared.pendingChat
            ]
            ()
    , test "research shows the server value, sends a toggle, and reports errors as notices" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" durableSnapshotJson sessionsModel

            offView =
                App.view loaded |> Query.fromHtml

            requested =
                Tuple.first (App.update (App.ComposerMsg (Composer.ResearchToggled True)) loaded)

            updated =
                sendEvent durableResearchOnMetaJson requested

            failed =
                Tuple.first (App.update (App.ResearchChanged (Err "research unavailable")) updated)
        in
        Expect.all
            [ \_ -> offView |> Query.find [ Selector.class "composer-research" ] |> Query.has [ Selector.attribute (Attr.attribute "aria-pressed" "false") ]
            , \_ -> offView |> Query.find [ Selector.class "composer-research" ] |> Event.simulate Event.click |> Event.expect (App.ComposerMsg (Composer.ResearchToggled True))
            , \_ -> App.view requested |> Query.fromHtml |> Query.find [ Selector.class "composer-research" ] |> Query.has [ Selector.attribute (Attr.attribute "aria-pressed" "false") ]
            , \_ -> App.view updated |> Query.fromHtml |> Query.find [ Selector.class "composer-research" ] |> Query.has [ Selector.attribute (Attr.attribute "aria-pressed" "true") ]
            , \_ -> App.view failed |> Query.fromHtml |> Query.find [ Selector.class "notice-error" ] |> Query.has [ Selector.text "Could not update research: research unavailable" ]
            ]
            ()
    , test "rename and delete follow session capabilities and delete confirms the chat name" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" durableSnapshotJson sessionsModel

            renaming =
                Tuple.first (App.update (App.StartRename "root") loaded)

            renamed =
                Tuple.first (App.update (App.RenameSaved "root" (Ok ())) renaming)

            confirming =
                Tuple.first (App.update (App.RequestDelete "root") loaded)

            failedDelete =
                Tuple.first (App.update (App.DeleteFinished "root" (Err "still busy")) confirming)
        in
        Expect.all
            [ \_ -> App.view loaded |> Query.fromHtml |> Query.find [ Selector.class "session-rename" ] |> Event.simulate Event.click |> Event.expect (App.StartRename "root")
            , \_ -> App.view loaded |> Query.fromHtml |> Query.find [ Selector.class "session-delete" ] |> Event.simulate Event.click |> Event.expect (App.RequestDelete "root")
            , \_ -> App.view renaming |> Query.fromHtml |> Query.find [ Selector.class "session-rename-input" ] |> Query.has [ Selector.attribute (Attr.value "Main session") ]
            , \_ -> Expect.equal Nothing renamed.renaming
            , \_ -> App.view confirming |> Query.fromHtml |> Query.find [ Selector.class "session-confirm-text" ] |> Query.has [ Selector.text "Delete Main session? This cannot be undone." ]
            , \_ -> App.view confirming |> Query.fromHtml |> Query.find [ Selector.class "session-confirm-delete" ] |> Event.simulate Event.click |> Event.expect (App.ConfirmDelete "root")
            , \_ -> App.view failedDelete |> Query.fromHtml |> Query.find [ Selector.class "notice-error" ] |> Query.has [ Selector.text "Could not delete chat: still busy" ]
            ]
            ()
    ]


treeTests : List Test
treeTests =
    [ test "renders roots and indented child subsessions with running status" <| \_ ->
        let
            model =
                sessionsModel
        in
        App.view model
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.findAll [ Selector.class "session-item" ] |> Query.count (Expect.equal 2)
                , \query -> query |> Query.find [ Selector.class "session-child", Selector.class "session-item" ] |> Query.has [ Selector.text "Explore#abcdef12" ]
                , \query -> query |> Query.find [ Selector.class "session-item-agent" ] |> Query.has [ Selector.text "Explore · Find things" ]
                , \query -> query |> Query.findAll [ Selector.class "session-item-status", Selector.text "running" ] |> Query.count (Expect.equal 2)
                ]
    , test "collapsing a root hides its children" <| \_ ->
        let
            ( collapsed, _ ) =
                App.update (App.ToggleRoot "root") sessionsModel
        in
        App.view collapsed
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.hasNot [ Selector.class "session-child" ]
                , \query -> query |> Query.find [ Selector.class "session-item-name", Selector.text "Main session" ] |> Query.has [ Selector.text "Main session" ]
                ]
    , test "the collapse control emits ToggleRoot for the root" <| \_ ->
        App.view sessionsModel
            |> Query.fromHtml
            |> Query.find [ Selector.class "session-collapse" ]
            |> Event.simulate Event.click
            |> Event.expect (App.ToggleRoot "root")
    ]


selectionTests : List Test
selectionTests =
    [ test "does not auto-select a child when the session list arrives" <| \_ ->
        let
            afterSessions =
                sendEvent childFirstSessionsJson emptyModel
        in
        Expect.equal (Just "root") afterSessions.loadingSession
    , test "selecting a child shows the same transcript and composer with a parent breadcrumb" <| \_ ->
        let
            loadedRoot =
                snapshotLoaded "root" rootSnapshotJson sessionsModel

            ( selecting, _ ) =
                App.update (App.SelectSession "child") loadedRoot

            selected =
                snapshotLoaded "child" childSnapshotJson selecting
        in
        Expect.all
            [ \_ -> Expect.equal (Just "child") selecting.loadingSession
            , \model -> Expect.equal (Just "child") (Maybe.map Session.id model.current)
            , \model ->
                App.view model
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "session-breadcrumb-parent" ]
                    |> Query.has [ Selector.text "← Main session" ]
            , \model ->
                App.view model
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "session-breadcrumb-parent" ]
                    |> Event.simulate Event.click
                    |> Event.expect (App.SelectSession "root")
            , \model ->
                App.view model
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.text "child hello" ]
                        , Query.find [ Selector.class "composer-input" ] >> Query.has []
                        ]
            ]
            selected
    , test "a finished child is read-only, hides unsupported controls, and shows its final status" <| \_ ->
        let
            ( initial, _ ) =
                App.init { sessionId = Nothing, token = Nothing, pdfViewerEnabled = False }

            afterSessions =
                sendEvent finishedSessionsJson initial

            ( selecting, _ ) =
                App.update (App.SelectSession "child-finished") afterSessions

            loaded =
                snapshotLoaded "child-finished" finishedSnapshotJson selecting
        in
        App.view loaded
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.find [ Selector.class "composer-input" ] |> Query.has [ Selector.disabled True ]
                , \query -> query |> Query.hasNot [ Selector.text "Send" ]
                , \query -> query |> Query.hasNot [ Selector.text "Compact" ]
                , \query -> query |> Query.hasNot [ Selector.text "New" ]
                , \query -> query |> Query.findAll [ Selector.class "session-item-status", Selector.text "completed" ] |> Query.count (Expect.equal 1)
                ]
    ]


orderingTests : List Test
orderingTests =
    [ test "buffers events while a snapshot loads and replays only newer sequence numbers" <| \_ ->
        let
            loading =
                sendEvent sessionsJson emptyModel

            buffered =
                loading
                    |> sendEvent """{"t":"message","sessionId":"root","seq":2,"message":{"role":"user","content":"stale old"}}"""
                    |> sendEvent """{"t":"message","sessionId":"root","seq":3,"message":{"role":"user","content":"newer"}}"""

            loaded =
                snapshotLoaded "root" rootSnapshotSeq2Json buffered

            afterStale =
                sendEvent """{"t":"message","sessionId":"root","seq":2,"message":{"role":"user","content":"duplicate"}}""" loaded

            afterNext =
                sendEvent """{"t":"message","sessionId":"root","seq":4,"message":{"role":"user","content":"next"}}""" afterStale
        in
        Expect.all
            [ \_ -> Expect.equal Nothing (Maybe.map Session.id buffered.current)
            , \_ -> Expect.equal 2 (List.length buffered.eventBuffer)
            , \_ -> Expect.equal [ "snapshot", "newer" ] (modelTexts loaded)
            , \_ -> Expect.equal [ "snapshot", "newer" ] (modelTexts afterStale)
            , \_ -> Expect.equal [ "snapshot", "newer", "next" ] (modelTexts afterNext)
            ]
            loaded
    , test "SSE reconnect requests a fresh snapshot and replays events that arrive during it" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootSnapshotJson (sendEvent sessionsJson emptyModel)

            ( reconnecting, _ ) =
                App.update App.StreamOpened loaded

            duringReload =
                sendEvent """{"t":"message","sessionId":"root","seq":5,"message":{"role":"user","content":"live"}}""" reconnecting

            reloaded =
                snapshotLoaded "root" reconnectedSnapshotJson duringReload
        in
        Expect.all
            [ \_ -> Expect.equal (Just "root") reconnecting.loadingSession
            , \_ -> Expect.equal (Just "root") (Maybe.map Session.id reconnecting.current)
            , \_ -> Expect.equal [ "snapshot" ] (modelTexts reconnecting)
            , \_ -> Expect.equal [ "snapshot" ] (modelTexts duringReload)
            , \_ -> Expect.equal [ "reloaded", "live" ] (modelTexts reloaded)
            ]
            ()
    ]


queueTests : List Test
queueTests =
    [ test "renders pi's queued steer and follow-up entries and skips lifecycle states from an older extension" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootQueueSnapshotJson sessionsModel
        in
        App.view loaded
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.findAll [ Selector.class "queued-message" ] |> Query.count (Expect.equal 2)
                , \query -> query |> Query.has [ Selector.class "queued-mode-label", Selector.text "Steer" ]
                , \query -> query |> Query.has [ Selector.class "queued-mode-label", Selector.text "Follow-up" ]
                , \query -> query |> Query.has [ Selector.class "queued-status-label", Selector.text "Queued" ]
                , \query -> query |> Query.has [ Selector.class "queued-text", Selector.text longFollowUp ]
                , \query -> query |> Query.hasNot [ Selector.text "already delivered" ]
                ]
    , test "a long multiline queued follow-up keeps its full content and is labeled follow-up" <| \_ ->
        let
            loaded =
                snapshotLoaded "root" rootQueueSnapshotJson sessionsModel
        in
        App.view loaded
            |> Query.fromHtml
            |> Query.find [ Selector.class "queued-message", Selector.class "queue-mode-follow-up" ]
            |> Expect.all
                [ Query.find [ Selector.class "queued-mode-label" ] >> Query.has [ Selector.text "Follow-up" ]
                , Query.find [ Selector.class "queued-text" ] >> Query.has [ Selector.text longFollowUp ]
                , Query.find [ Selector.class "queued-status-label" ] >> Query.has [ Selector.text "Queued" ]
                ]
    , test "switching between parent and child sessions switches the visible queue and ignores other session events" <| \_ ->
        let
            rootLoaded =
                snapshotLoaded "root" rootQueueSnapshotJson sessionsModel

            ( selecting, _ ) =
                App.update (App.SelectSession "child") rootLoaded

            childLoaded =
                snapshotLoaded "child" childQueueSnapshotJson selecting

            withRootEvent =
                sendEvent """{"t":"queue","sessionId":"root","queue":[{"id":"r2","text":"root event only","mode":"steer","order":2,"status":"queued"}]}""" childLoaded

            withChildEvent =
                sendEvent """{"t":"queue","sessionId":"child","queue":[{"id":"c2","text":"child updated follow-up","mode":"followUp","order":2,"status":"queued"}]}""" withRootEvent
        in
        Expect.all
            [ \_ ->
                App.view rootLoaded
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.text longFollowUp ]
                        , Query.hasNot [ Selector.text "child queued" ]
                        ]
            , \_ ->
                App.view childLoaded
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.text "child queued" ]
                        , Query.hasNot [ Selector.text longFollowUp ]
                        ]
            , \_ ->
                App.view withRootEvent
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.text "child queued" ]
                        , Query.hasNot [ Selector.text "root event only" ]
                        ]
            , \_ ->
                App.view withChildEvent
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.text "child updated follow-up" ]
                        , Query.hasNot [ Selector.text "child queued" ]
                        ]
            ]
            ()
    , test "running child composer shows steer/follow-up controls and finished child remains read-only" <| \_ ->
        let
            rootLoaded =
                snapshotLoaded "root" rootQueueSnapshotJson sessionsModel

            ( selectingChild, _ ) =
                App.update (App.SelectSession "child") rootLoaded

            childLoaded =
                snapshotLoaded "child" childQueueSnapshotJson selectingChild

            ( selectingFinished, _ ) =
                App.update (App.SelectSession "child-finished") sessionsModel

            finishedLoaded =
                snapshotLoaded "child-finished" finishedSnapshotJson selectingFinished
        in
        Expect.all
            [ \_ ->
                App.view childLoaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-status" ]
                    >> Query.has [ Selector.text "Pending — Steer: 0, Follow-up: 1" ]
            , \_ ->
                App.view childLoaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-steer" ]
                    |> Query.has []
            , \_ ->
                App.view childLoaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-follow-up" ]
                    |> Query.has []
            , \_ ->
                App.view childLoaded
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-clear" ]
                    |> Query.has []
            , \_ ->
                App.view finishedLoaded
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.hasNot [ Selector.class "composer-clear" ]
                        , Query.hasNot [ Selector.class "composer-steer" ]
                        , Query.find [ Selector.class "composer-input" ] >> Query.has [ Selector.disabled True ]
                        ]
            ]
            ()
    ]


-- HELPERS


emptyModel : App.Model
emptyModel =
    Tuple.first (App.init { sessionId = Nothing, token = Nothing, pdfViewerEnabled = False })


sessionsModel : App.Model
sessionsModel =
    sendEvent sessionsJson emptyModel


modelTexts : App.Model -> List String
modelTexts model =
    case model.current of
        Just session ->
            List.concatMap messageText (Session.messages session)

        Nothing ->
            []


messageText : Protocol.Message -> List String
messageText message =
    case message of
        Protocol.UserMessage user ->
            blockTexts user.content

        _ ->
            []


blockTexts : List Protocol.Block -> List String
blockTexts blocks =
    List.filterMap
        (\block ->
            case block of
                Protocol.Text content ->
                    Just content

                _ ->
                    Nothing
        )
        blocks


sendEvent : String -> App.Model -> App.Model
sendEvent json model =
    Tuple.first (App.update (App.ServerEvent (jsonValue json)) model)


snapshotLoaded : String -> String -> App.Model -> App.Model
snapshotLoaded id json model =
    Tuple.first (App.update (App.SnapshotLoaded id (snapshotFrom json)) model)


jsonValue : String -> Decode.Value
jsonValue json =
    Result.withDefault Encode.null (Decode.decodeString Decode.value json)


snapshotFrom : String -> Protocol.Snapshot
snapshotFrom json =
    case
        Decode.decodeString Decode.value json
            |> Result.mapError Decode.errorToString
            |> Result.andThen Protocol.decodeSnapshot
    of
        Ok snapshot ->
            snapshot

        Err _ ->
            fallbackSnapshot


fallbackSnapshot : Protocol.Snapshot
fallbackSnapshot =
    { meta =
        { id = "fallback"
        , name = Nothing
        , cwd = Nothing
        , model = Nothing
        , models = []
        , thinkingLevel = Nothing
        , thinkingLevels = []
        , research = Nothing
        , status = Protocol.Offline
        , controllable = False
        , capabilities =
            { prompt = False
            , steer = False
            , followUp = False
            , abort = False
            , compact = False
            , newSession = False
            , model = False
            , thinking = False
            , research = False
            , rename = False
            , delete = False
            }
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
    , messages = []
    , partial = Nothing
    , tools = []
    , tasks = []
    , queue = []
    , seq = 0
    }


sessionsJson : String
sessionsJson =
    """
    {"t":"sessions","sessions":[
      {"id":"root","name":"Main session","status":"running","controllable":true},
      {"id":"child","name":"Explore#abcdef12","parentId":"root","agentId":"abcdef12-3456-7890-abcd-ef1234567890",
       "agentType":"Explore","agentDescription":"Find things","agentStatus":"running","depth":1,"order":1,
       "status":"idle","controllable":true,
       "capabilities":{"prompt":true,"steer":false,"followUp":false,"abort":true,"compact":true,"newSession":false,"model":true,"thinking":true}}
    ]}
    """


childFirstSessionsJson : String
childFirstSessionsJson =
    """
    {"t":"sessions","sessions":[
      {"id":"child","name":"Explore#abcdef12","parentId":"root","agentId":"abcdef12-3456-7890-abcd-ef1234567890",
       "agentType":"Explore","agentDescription":"Find things","agentStatus":"running","depth":1,"order":1,
       "status":"running","controllable":true},
      {"id":"root","name":"Main session","status":"running","controllable":true}
    ]}
    """


finishedSessionsJson : String
finishedSessionsJson =
    """
    {"t":"sessions","sessions":[
      {"id":"root","name":"Main session","status":"running","controllable":true},
      {"id":"child-finished","name":"Explore#deadbeef","parentId":"root","agentId":"deadbeef-3456-7890-abcd-ef1234567890",
       "agentType":"Explore","agentDescription":"Done work","agentStatus":"completed","depth":1,"order":1,
       "status":"ended","controllable":false,
       "capabilities":{"prompt":false,"steer":false,"followUp":false,"abort":false,"compact":false,"newSession":false,"model":false,"thinking":false}}
    ]}
    """


rootSnapshotJson : String
rootSnapshotJson =
    """
    {"meta":{"id":"root","name":"Main session","status":"running","controllable":true},
     "messages":[{"role":"user","content":[{"type":"text","text":"snapshot"}]}],
     "partial":null,"tools":[],"tasks":[],"seq":2}
    """


rootSnapshotSeq2Json : String
rootSnapshotSeq2Json =
    rootSnapshotJson


reconnectedSnapshotJson : String
reconnectedSnapshotJson =
    """
    {"meta":{"id":"root","name":"Main session","status":"running","controllable":true},
     "messages":[{"role":"user","content":[{"type":"text","text":"reloaded"}]}],
     "partial":null,"tools":[],"tasks":[],"seq":4}
    """


childSnapshotJson : String
childSnapshotJson =
    """
    {"meta":{"id":"child","name":"Explore#abcdef12","parentId":"root","agentId":"abcdef12-3456-7890-abcd-ef1234567890",
       "agentType":"Explore","agentDescription":"Find things","agentStatus":"running","depth":1,"order":1,
       "linkage":"inferred","status":"running","controllable":true,
       "capabilities":{"prompt":true,"steer":true,"followUp":true,"abort":true,"compact":true,"newSession":false,"model":true,"thinking":true}},
     "messages":[{"role":"user","content":[{"type":"text","text":"child hello"}]}],
     "partial":null,"tools":[],"tasks":[],"seq":1}
    """


finishedSnapshotJson : String
finishedSnapshotJson =
    """
    {"meta":{"id":"child-finished","name":"Explore#deadbeef","parentId":"root","agentId":"deadbeef-3456-7890-abcd-ef1234567890",
       "agentType":"Explore","agentDescription":"Done work","agentStatus":"completed","depth":1,"order":1,
       "linkage":"inferred","status":"ended","controllable":false,
       "capabilities":{"prompt":false,"steer":false,"followUp":false,"abort":false,"compact":false,"newSession":false,"model":false,"thinking":false}},
     "messages":[{"role":"user","content":[{"type":"text","text":"done"}]}],
     "partial":null,"tools":[],"tasks":[],"seq":1}
    """


durableSnapshotJson : String
durableSnapshotJson =
    """
    {"meta":{"id":"root","name":"Main session","status":"running","controllable":true,
      "research":false,
      "capabilities":{"prompt":true,"steer":true,"followUp":true,"abort":true,"compact":true,"newSession":true,"model":true,"thinking":true,
        "research":true,"rename":true,"delete":true}},
     "messages":[{"role":"user","content":[{"type":"text","text":"snapshot"}]}],
     "partial":null,"tools":[],"tasks":[],"seq":2}
    """


durableResearchOnMetaJson : String
durableResearchOnMetaJson =
    """
    {"t":"meta","sessionId":"root","meta":{"id":"root","name":"Main session","status":"running","controllable":true,
      "research":true,
      "capabilities":{"prompt":true,"steer":true,"followUp":true,"abort":true,"compact":true,"newSession":true,"model":true,"thinking":true,
        "research":true,"rename":true,"delete":true}}}
    """


durableNewChatSessionsJson : String
durableNewChatSessionsJson =
    """
    {"t":"sessions","sessions":[
      {"id":"root","name":"Main session","status":"running","controllable":true},
      {"id":"new-chat","name":"New chat","status":"idle","controllable":true}
    ]}
    """


longFollowUp : String
longFollowUp =
    "Follow-up: BTW through a deepseek-flash agent lets also implement task display, the task listing should be a drawer, we have tasks I cannot see:\n  indented line\nlast line"


rootQueueSnapshotJson : String
rootQueueSnapshotJson =
    "{\"meta\":{\"id\":\"root\",\"name\":\"Main session\",\"status\":\"running\",\"controllable\":true},\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"snapshot\"}]}],\"partial\":null,\"tools\":[],\"tasks\":[],\"queue\":[{\"id\":\"r1\",\"text\":\"queued steer\",\"mode\":\"steer\",\"order\":1,\"status\":\"queued\"},{\"id\":\"r2\",\"text\":\"" ++ escapeJsonText longFollowUp ++ "\",\"mode\":\"followUp\",\"order\":2,\"status\":\"queued\"},{\"id\":\"r3\",\"text\":\"already delivered\",\"mode\":\"followUp\",\"order\":3,\"status\":\"delivered\"}],\"seq\":2}"


childQueueSnapshotJson : String
childQueueSnapshotJson =
    "{\"meta\":{\"id\":\"child\",\"name\":\"Explore#abcdef12\",\"parentId\":\"root\",\"agentId\":\"abcdef12-3456-7890-abcd-ef1234567890\",\"agentType\":\"Explore\",\"agentDescription\":\"Find things\",\"agentStatus\":\"running\",\"depth\":1,\"order\":1,\"linkage\":\"inferred\",\"status\":\"running\",\"controllable\":true,\"capabilities\":{\"prompt\":true,\"steer\":true,\"followUp\":true,\"abort\":true,\"compact\":true,\"newSession\":false,\"model\":true,\"thinking\":true}},\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"child hello\"}]}],\"partial\":null,\"tools\":[],\"tasks\":[],\"queue\":[{\"id\":\"c1\",\"text\":\"child queued\",\"mode\":\"followUp\",\"order\":1,\"status\":\"queued\"}],\"seq\":1}"


escapeJsonText : String -> String
escapeJsonText value =
    value
        |> String.replace "\\" "\\\\"
        |> String.replace "\"" "\\\""
        |> String.replace "\n" "\\n"
        |> String.replace "\r" "\\r"
        |> String.replace "\t" "\\t"
