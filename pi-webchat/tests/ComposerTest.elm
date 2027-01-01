module ComposerTest exposing (suite)

import Expect
import Html.Attributes as Attr
import PiWebchat.Composer as Composer
import PiWebchat.Protocol as Protocol
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Composer"
        [ describe "running controls" runningTests
        , describe "idle and read-only states" stateTests
        , describe "research toggle" researchTests
        , describe "phone presentation" phoneTests
        ]


runningTests : List Test
runningTests =
    [ test "shows explicit steer, follow-up, abort and clear controls while running" <| \_ ->
        let
            config =
                runningConfig "next message"
        in
        Composer.view config
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.has [ Selector.class "composer-mode-hint", Selector.text "Running: Steer delivers after the current tool batch; Follow-up waits for the run to settle. Enter queues a steer." ]
                , \query -> query |> Query.findAll [ Selector.class "composer-steer" ] |> Query.count (Expect.equal 1)
                , \query -> query |> Query.findAll [ Selector.class "composer-follow-up" ] |> Query.count (Expect.equal 1)
                , \query -> query |> Query.findAll [ Selector.class "composer-abort" ] |> Query.count (Expect.equal 1)
                , \query -> query |> Query.findAll [ Selector.class "composer-clear" ] |> Query.count (Expect.equal 1)
                , \query -> query |> Query.hasNot [ Selector.text "Send" ]
                ]
    , test "steer and follow-up buttons emit their mode" <| \_ ->
        let
            html =
                Composer.view (runningConfig "next message") |> Query.fromHtml
        in
        Expect.all
            [ \_ ->
                html
                    |> Query.find [ Selector.class "composer-steer" ]
                    |> Event.simulate Event.click
                    |> Event.expect (Composer.Prompt (Just "steer"))
            , \_ ->
                html
                    |> Query.find [ Selector.class "composer-follow-up" ]
                    |> Event.simulate Event.click
                    |> Event.expect (Composer.Prompt (Just "followUp"))
            , \_ ->
                html
                    |> Query.find [ Selector.class "composer-clear" ]
                    |> Event.simulate Event.click
                    |> Event.expect Composer.ClearQueue
            ]
            ()
    , test "counts only pi's pending items and disables sending with an empty draft" <| \_ ->
        let
            config =
                runningConfig ""
        in
        Composer.view config
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.has [ Selector.class "composer-queue-summary", Selector.text "Pending — Steer: 0, Follow-up: 1" ]
                , \query -> query |> Query.find [ Selector.class "composer-steer" ] |> Query.has [ Selector.disabled True ]
                , \query -> query |> Query.find [ Selector.class "composer-follow-up" ] |> Query.has [ Selector.disabled True ]
                ]
    ]


stateTests : List Test
stateTests =
    [ test "idle composer sends a normal prompt and hides run controls" <| \_ ->
        let
            base =
                runningConfig "hello"

            config =
                { base
                    | status = Protocol.Idle
                    , queue = []
                }
        in
        Composer.view config
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.find [ Selector.class "composer-send" ] |> Event.simulate Event.click |> Event.expect (Composer.Prompt Nothing)
                , \query -> query |> Query.hasNot [ Selector.class "composer-steer" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-clear" ]
                ]
    , test "read-only finished sessions hide prompt, run and queue controls" <| \_ ->
        let
            readOnly =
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
            base =
                runningConfig "ignored"

            config =
                { base
                    | status = Protocol.Running
                    , capabilities = readOnly
                }
        in
        Composer.view config
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.find [ Selector.class "composer-input" ] |> Query.has [ Selector.disabled True ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-send" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-steer" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-follow-up" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-abort" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-clear" ]
                ]
    ]


researchTests : List Test
researchTests =
    [ test "research toggle shows the server value and emits the next value" <| \_ ->
        let
            base =
                runningConfig "hello"

            capabilities =
                base.capabilities

            enabledCapabilities =
                { capabilities | research = True }

            off =
                { base
                    | capabilities = enabledCapabilities
                    , research = Just False
                }

            on =
                { off | research = Just True }
        in
        Expect.all
            [ \_ ->
                Composer.view off
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-research" ]
                    |> Expect.all
                        [ Query.has
                            [ Selector.attribute (Attr.attribute "aria-label" "Research")
                            , Selector.attribute (Attr.attribute "aria-pressed" "false")
                            , Selector.text "Research off"
                            ]
                        , Query.hasNot [ Selector.disabled True ]
                        , \button -> button |> Event.simulate Event.click |> Event.expect (Composer.ResearchToggled True)
                        ]
            , \_ ->
                Composer.view on
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "composer-research" ]
                    |> Expect.all
                        [ Query.has
                            [ Selector.attribute (Attr.attribute "aria-pressed" "true")
                            , Selector.text "Research on"
                            ]
                        , \button -> button |> Event.simulate Event.click |> Event.expect (Composer.ResearchToggled False)
                        ]
            ]
            ()
    , test "hides the research toggle without the capability" <| \_ ->
        Composer.view (runningConfig "hello")
            |> Query.fromHtml
            |> Query.hasNot [ Selector.class "composer-research" ]
    ]


phoneTests : List Test
phoneTests =
    [ test "uses a one-line input and a compact pending-queue island" <| \_ ->
        Composer.view (runningConfig "next message")
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.find [ Selector.class "composer-input" ] |> Query.has [ Selector.attribute (Attr.rows 1) ]
                , \query -> query |> Query.find [ Selector.class "composer-phone-queue" ] |> Query.has [ Selector.text "Follow-up 1 · Not sent 1" ]
                , \query -> query |> Query.has [ Selector.class "has-draft" ]
                , \query ->
                    query
                        |> Query.find [ Selector.class "composer-phone-clear" ]
                        |> Event.simulate Event.click
                        |> Event.expect Composer.ClearQueue
                ]
    , test "an empty draft with only failed sends can still clear them" <| \_ ->
        let
            base =
                runningConfig ""

            failedOnly =
                List.filter (\item -> item.status == Protocol.QueueFailed) base.queue
        in
        Composer.view { base | queue = failedOnly }
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.hasNot [ Selector.class "has-draft" ]
                , \query -> query |> Query.find [ Selector.class "composer-phone-queue" ] |> Query.has [ Selector.text "Not sent 1" ]
                , \query -> query |> Query.has [ Selector.class "composer-clear" ]
                ]
    , test "uploaded paths follow the draft" <| \_ ->
        Composer.promptText "Look at this\n" [ "/tmp/a.png", "/tmp/b c.pdf" ]
            |> Expect.equal "Look at this\n\nAttached files:\n- `/tmp/a.png`\n- `/tmp/b c.pdf`"
    , test "files can be sent without a draft" <| \_ ->
        Composer.promptText "  " [ "/tmp/a.png" ]
            |> Expect.equal "Attached files:\n- `/tmp/a.png`"
    , test "a prompt without files is sent as typed" <| \_ ->
        Composer.promptText " as typed " []
            |> Expect.equal " as typed "
    , test "the attach button follows the prompt capability" <| \_ ->
        Composer.view (runningConfig "")
            |> Query.fromHtml
            |> Query.has [ Selector.class "composer-attach" ]
    , test "an empty queue shows no queue island" <| \_ ->
        let
            base =
                runningConfig ""
        in
        Composer.view { base | queue = [] }
            |> Query.fromHtml
            |> Expect.all
                [ \query -> query |> Query.hasNot [ Selector.class "composer-phone-queue" ]
                , \query -> query |> Query.hasNot [ Selector.class "composer-clear" ]
                ]
    ]


runningConfig : String -> Composer.Config
runningConfig draft =
    { composer = { draft = draft, files = [], uploading = False }
    , status = Protocol.Running
    , models = []
    , model = Nothing
    , thinkingLevels = []
    , thinkingLevel = Nothing
    , research = Nothing
    , capabilities =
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
    , queue =
        [ { id = "q-1"
          , text = "Follow-up: BTW through a deepseek-flash agent lets also implement task display\nline two"
          , mode = Protocol.QueueFollowUp
          , order = 1
          , status = Protocol.QueueQueued
          , createdAt = Nothing
          , updatedAt = Nothing
          , error = Nothing
          }
        , { id = "q-2"
          , text = "steer now"
          , mode = Protocol.QueueSteer
          , order = 2
          , status = Protocol.QueueFailed
          , createdAt = Nothing
          , updatedAt = Nothing
          , error = Nothing
          }
        ]
    }
