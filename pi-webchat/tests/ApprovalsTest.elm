module ApprovalsTest exposing (suite)

import Expect
import Html.Attributes
import Json.Decode as Decode
import Json.Encode as Encode
import Html
import PiWebchat.Approvals as Approvals exposing (Decision(..), Kind(..), Link(..))
import PiWebchat.Protocol exposing (ApprovalPhase(..), ApprovalRecord)
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Time


suite : Test
suite =
    describe "Approvals"
        [ describe "decoding" decodingTests
        , describe "state" stateTests
        , describe "view" viewTests
        , describe "feed" feedTests
        ]


command : String
command =
    "ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && pass-sandbox unlock pi/rc-agent-token -t 900'"


eventJson : String
eventJson =
    """
    {"t":"approvals","approvals":[
      {"id":"a1","kind":"approval","scope":"34fdcbbf04dc","dir":"/Users/maca/nix","entry":"pi/token",
       "params":[{"label":"action","value":"decrypt pi/token"},{"label":"because","value":"deploy"},{"label":"from","value":"bash"}],"expiresAt":1900000000000,
       "createdAt":1899999700000,"targets":[{"session":"s1","link":"process"},{"session":"s9","link":"telepathy"}]},
      {"id":"c1","kind":"cold","scope":"34fdcbbf04dc","dir":"/Users/maca/nix","entry":"pi/rc-agent-token",
       "params":[{"label":"action","value":"decrypt"}],"expiresAt":1900000000000,"createdAt":1899999700000,"command":"ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && pass-sandbox unlock pi/rc-agent-token -t 900'"},
      {"id":"x1","kind":"exec","scope":"34fdcbbf04dc","dir":"/","entry":"","params":[],"expiresAt":0},
      {"id":"c2","kind":"cold","scope":"34fdcbbf04dc","dir":"/","entry":"pi/x","params":[],"expiresAt":0},
      {"id":"x2","kind":"approval","scope":"34fdcbbf04dc","dir":"/","entry":"pi/x","params":"not a list","expiresAt":0}
    ]}
    """


decoded : List Approvals.Prompt
decoded =
    Decode.decodeString Decode.value eventJson
        |> Result.toMaybe
        |> Maybe.andThen Approvals.decodeEvent
        |> Maybe.withDefault []


warm : Approvals.Prompt
warm =
    { id = "a1"
    , kind = Approval
    , scope = "34fdcbbf04dc"
    , dir = "/Users/maca/nix"
    , entry = "pi/token"
    , params =
        [ { label = "action", value = "decrypt pi/token" }
        , { label = "because", value = "deploy" }
        , { label = "from", value = "bash" }
        ]
    , expiresAt = 1900000000000
    , createdAt = 1899999700000
    , targets = [ { session = "s1", link = Process, shared = 1 } ]
    , command = Nothing
    }


cold : Approvals.Prompt
cold =
    { warm
        | id = "c1"
        , kind = Cold
        , entry = "pi/rc-agent-token"
        , params = [ { label = "action", value = "decrypt" } ]
        , targets = []
        , command = Just command
    }


withPrompts : List Approvals.Prompt -> Approvals.Model
withPrompts list =
    Approvals.setPrompts list Approvals.init


decodingTests : List Test
decodingTests =
    [ test "keeps valid prompts and links and drops unknown kinds, links, malformed params and cold notices without a command" <| \_ ->
        Expect.equal [ warm, cold ] decoded
    , test "other server events are not approval events" <| \_ ->
        Approvals.decodeEvent (Encode.object [ ( "t", Encode.string "sessions" ), ( "sessions", Encode.list identity [] ) ])
            |> Expect.equal Nothing
    , test "a decision carries only scope, id and the answer" <| \_ ->
        Approvals.encodeDecision cold Deny
            |> Encode.encode 0
            |> Expect.equal "{\"scope\":\"34fdcbbf04dc\",\"id\":\"c1\",\"decision\":\"deny\"}"
    ]


stateTests : List Test
stateTests =
    [ test "a decision is in flight until answered, and only once" <| \_ ->
        let
            ( deciding, _ ) =
                Approvals.update [] (Approvals.Decide warm Allow) (withPrompts [ warm ])

            ( again, _ ) =
                Approvals.update [] (Approvals.Decide warm Deny) deciding
        in
        Expect.all
            [ \model -> Expect.equal [ "a1" ] model.deciding
            , \_ -> Expect.equal deciding again
            ]
            deciding
    , test "a cold notice cannot be approved, only dismissed" <| \_ ->
        let
            model =
                withPrompts [ cold ]

            ( approved, _ ) =
                Approvals.update [] (Approvals.Decide cold Allow) model

            ( dismissed, _ ) =
                Approvals.update [] (Approvals.Decide cold Deny) model
        in
        Expect.all
            [ \_ -> Expect.equal [] approved.deciding
            , \_ -> Expect.equal [ "c1" ] dismissed.deciding
            ]
            ()
    , test "a successful decision removes the prompt; a failure keeps it and reports" <| \_ ->
        let
            ( deciding, _ ) =
                Approvals.update [] (Approvals.Decide warm Allow) (withPrompts [ warm, cold ])

            ( done, _ ) =
                Approvals.update [] (Approvals.Decided "a1" Allow (Ok ())) deciding

            ( failed, _ ) =
                Approvals.update [] (Approvals.Decided "a1" Allow (Err "prompt is gone or already decided")) deciding
        in
        Expect.all
            [ \_ -> Expect.equal [ cold ] (Approvals.prompts done)
            , \_ -> Expect.equal [] done.deciding
            , \_ -> Expect.equal [ warm, cold ] (Approvals.prompts failed)
            , \_ -> Expect.equal [ ( "a1", "prompt is gone or already decided" ) ] failed.errors
            , \_ -> Expect.equal [ ( "a1", "allowed" ) ] done.answered
            ]
            ()
    , test "the daemon's list replaces local state and forgets decisions for vanished prompts" <| \_ ->
        let
            ( deciding, _ ) =
                Approvals.update [] (Approvals.Decide warm Allow) (withPrompts [ warm ])
        in
        Approvals.setPrompts [ cold ] deciding
            |> Expect.all
                [ \model -> Expect.equal [ cold ] (Approvals.prompts model)
                , \model -> Expect.equal [] model.deciding
                ]
    ]


viewTests : List Test
viewTests =
    [ test "a warm prompt shows the annotation as a clean label/value grid with Allow and Deny" <| \_ ->
        Approvals.card (withPrompts [ warm ]) (Just "s1") warm
            |> Query.fromHtml
            |> Expect.all
                [ Query.find [ Selector.class "approval-annotation" ] >> Query.has [ Selector.class "approval-param-action" ]
                , Query.find [ Selector.class "approval-param-action" ] >> Query.find [ Selector.class "approval-param-value" ] >> Query.has [ Selector.text "decrypt pi/token" ]
                , Query.find [ Selector.class "approval-param-because" ] >> Query.has [ Selector.class "approval-claim" ]
                , Query.find [ Selector.class "approval-claim" ] >> Query.has [ Selector.text "agent's claim" ]
                , Query.find [ Selector.class "approval-param-because" ] >> Query.find [ Selector.class "approval-param-text" ] >> Query.has [ Selector.text "deploy" ]
                , Query.find [ Selector.class "approval-param-from" ] >> Query.find [ Selector.class "approval-param-text" ] >> Query.has [ Selector.text "bash" ]
                , Query.find [ Selector.class "approval-entry" ] >> Query.has [ Selector.text "pi/token" ]
                , Query.find [ Selector.class "approval-allow" ] >> Event.simulate Event.click >> Event.expect (Approvals.Decide warm Allow)
                , Query.find [ Selector.class "approval-deny" ] >> Event.simulate Event.click >> Event.expect (Approvals.Decide warm Deny)
                , Query.hasNot [ Selector.class "approval-command" ]
                , Query.hasNot [ Selector.class "approval-text" ]
                , Query.hasNot [ Selector.class "approval-note" ]
                , Query.hasNot [ Selector.tag "pre" ]
                , Query.hasNot [ Selector.tag "input" ]
                ]
    , test "buttons are disabled while a decision is in flight" <| \_ ->
        Approvals.update [] (Approvals.Decide warm Allow) (withPrompts [ warm ])
            |> Tuple.first
            |> (\model -> Approvals.card model (Just "s1") warm)
            |> Query.fromHtml
            |> Query.find [ Selector.class "approval-allow" ]
            |> Query.has [ Selector.disabled True ]
    , test "a cold notice shows the command to run and only a dismissal" <| \_ ->
        Approvals.card (withPrompts [ cold ]) Nothing cold
            |> Query.fromHtml
            |> Expect.all
                [ Query.find [ Selector.class "approval-command" ] >> Query.has [ Selector.text command, Selector.id "approval-command-c1" ]
                , Query.find [ Selector.class "approval-help" ] >> Query.has [ Selector.text "then retry the read" ]
                , Query.find [ Selector.class "approval-unlock-entry" ] >> Query.has [ Selector.text "pi/rc-agent-token" ]
                , Query.has [ Selector.class "approval-cold", Selector.id "approval-card-c1", Selector.attribute (Html.Attributes.attribute "role" "alert") ]
                , Query.find [ Selector.class "approval-annotation" ] >> Query.has [ Selector.class "approval-param-action" ]
                , Query.find [ Selector.class "approval-param-action" ] >> Query.find [ Selector.class "approval-param-value" ] >> Query.has [ Selector.text "decrypt" ]
                , Query.find [ Selector.class "approval-dismiss" ] >> Event.simulate Event.click >> Event.expect (Approvals.Decide cold Deny)
                , Query.find [ Selector.class "approval-copy" ] >> Query.has [ Selector.attribute (Html.Attributes.attribute "data-copy-target" "approval-command-c1") ]
                , Query.hasNot [ Selector.class "approval-allow" ]
                , Query.hasNot [ Selector.tag "input" ]
                , Query.hasNot [ Selector.tag "textarea" ]
                ]
    , test "a cold notice counts down to its expiry once the clock ticks" <| \_ ->
        Approvals.update [] (Approvals.Tick (Time.millisToPosix (cold.expiresAt - 299500))) (withPrompts [ cold ])
            |> Tuple.first
            |> (\model -> Approvals.card model Nothing cold)
            |> Query.fromHtml
            |> Query.find [ Selector.class "approval-expiry" ]
            |> Query.has [ Selector.text "expires in 4:59" ]
    , test "the countdown stops at zero" <| \_ ->
        Approvals.update [] (Approvals.Tick (Time.millisToPosix (cold.expiresAt + 5000))) (withPrompts [ cold ])
            |> Tuple.first
            |> (\model -> Approvals.card model Nothing cold)
            |> Query.fromHtml
            |> Query.find [ Selector.class "approval-expiry" ]
            |> Query.has [ Selector.text "expires in 0:00" ]
    , test "a failed decision is shown" <| \_ ->
        Approvals.update [] (Approvals.Decided "a1" Allow (Err "gate is unreachable")) (withPrompts [ warm ])
            |> Tuple.first
            |> (\model -> Approvals.card model (Just "s1") warm)
            |> Query.fromHtml
            |> Query.find [ Selector.class "approval-error" ]
            |> Query.has [ Selector.text "gate is unreachable" ]
    ]


pendingRecord : String -> ApprovalRecord
pendingRecord promptId =
    { id = promptId
    , scope = "34fdcbbf04dc"
    , phase = RecordPending { kind = "approval", entry = "pi/token", dir = "/Users/maca/nix", action = Just "decrypt pi/token", link = "process" }
    , timestamp = Just 1899999700000
    }


resolvedRecord : String -> String -> ApprovalRecord
resolvedRecord promptId outcome =
    { id = promptId, scope = "34fdcbbf04dc", phase = RecordResolved outcome, timestamp = Just 1899999760000 }


renderRecord : Approvals.Model -> String -> List ApprovalRecord -> ApprovalRecord -> Query.Single Approvals.Msg
renderRecord model sessionId records record =
    (Approvals.feed model sessionId records).record record
        |> List.singleton
        |> Html.div []
        |> Query.fromHtml


feedTests : List Test
feedTests =
    [ test "a live prompt this session recorded is answered at the record's place" <| \_ ->
        let
            records =
                [ pendingRecord "a1" ]

            model =
                withPrompts [ warm ]
        in
        Expect.all
            [ \_ ->
                renderRecord model "s1" records (pendingRecord "a1")
                    |> Query.find [ Selector.class "approval-allow" ]
                    |> Event.simulate Event.click
                    |> Event.expect (Approvals.Decide warm Allow)
            , \_ -> Expect.equal [] (List.map Tuple.first (Approvals.feed model "s1" records).unrecorded)
            ]
            ()
    , test "a live prompt with no record yet is placed by when it appeared, in its sessions and as unlinked everywhere" <| \_ ->
        let
            model =
                withPrompts [ warm, cold ]
        in
        Expect.all
            [ \_ -> Expect.equal [ warm.createdAt, cold.createdAt ] (List.map Tuple.first (Approvals.feed model "s1" []).unrecorded)
            , \_ -> Expect.equal [ cold.createdAt ] (List.map Tuple.first (Approvals.feed model "s2" []).unrecorded)
            , \_ -> Expect.equal 1 (List.length (Approvals.unlinked model))
            ]
            ()
    , test "once resolved, a prompt is one compact line with its outcome and nothing to act on" <| \_ ->
        let
            records =
                [ pendingRecord "a1", resolvedRecord "a1" "allowed" ]
        in
        Expect.all
            [ \_ ->
                renderRecord Approvals.init "s1" records (pendingRecord "a1")
                    |> Expect.all
                        [ Query.find [ Selector.class "approval-record-outcome" ] >> Query.has [ Selector.text "Allowed" ]
                        , Query.find [ Selector.class "approval-record-time" ] >> Query.has [ Selector.text ":" ]
                        , Query.find [ Selector.class "approval-record-entry" ] >> Query.has [ Selector.text "pi/token" ]
                        , Query.hasNot [ Selector.tag "button" ]
                        , Query.hasNot [ Selector.tag "pre" ]
                        ]
            , \_ ->
                renderRecord Approvals.init "s1" records (resolvedRecord "a1" "allowed")
                    |> Query.hasNot [ Selector.class "approval-record" ]
            , \_ ->
                renderRecord Approvals.init "s1" [ resolvedRecord "c9" "unlocked" ] (resolvedRecord "c9" "unlocked")
                    |> Query.find [ Selector.class "approval-record-outcome" ]
                    |> Query.has [ Selector.text "Unlocked" ]
            ]
            ()
    , test "a record of a live prompt linked to another session stays a record" <| \_ ->
        renderRecord (withPrompts [ warm ]) "s2" [ pendingRecord "a1" ] (pendingRecord "a1")
            |> Expect.all
                [ Query.has [ Selector.class "approval-record" ]
                , Query.hasNot [ Selector.tag "button" ]
                ]
    , test "an answer given here shows until pi records the outcome" <| \_ ->
        let
            ( deciding, _ ) =
                Approvals.update [] (Approvals.Decide warm Deny) (withPrompts [ warm ])

            ( done, _ ) =
                Approvals.update [] (Approvals.Decided "a1" Deny (Ok ())) deciding
        in
        renderRecord done "s1" [ pendingRecord "a1" ] (pendingRecord "a1")
            |> Query.find [ Selector.class "approval-record-outcome" ]
            |> Query.has [ Selector.text "Denied" ]
    , test "how a prompt reached a feed is said when it is not simply this session's own" <| \_ ->
        let
            shared =
                { warm | targets = [ { session = "s1", link = Process, shared = 3 }, { session = "s2", link = InScope, shared = 1 } ] }

            model =
                withPrompts [ shared ]
        in
        Expect.all
            [ \_ -> Approvals.card model (Just "s1") shared |> Query.fromHtml |> Query.find [ Selector.class "approval-link-shared" ] |> Query.has [ Selector.text "3 sessions share" ]
            , \_ -> Approvals.card model (Just "s2") shared |> Query.fromHtml |> Query.find [ Selector.class "approval-link-unattributed" ] |> Query.has [ Selector.text "Unattributed" ]
            , \_ -> Approvals.card model (Just "s1") warm |> Query.fromHtml |> Query.hasNot [ Selector.class "approval-link" ]
            , \_ -> Approvals.card model Nothing cold |> Query.fromHtml |> Query.find [ Selector.class "approval-link-unlinked" ] |> Query.has [ Selector.text "Not linked" ]
            ]
            ()
    , test "pending counts follow the links" <| \_ ->
        let
            model =
                withPrompts [ warm, cold, { warm | id = "a2", targets = [ { session = "s2", link = Ancestor, shared = 1 } ] } ]
        in
        Expect.all
            [ \_ -> Expect.equal 1 (Approvals.pendingIn model "s1")
            , \_ -> Expect.equal [ "s1", "s2" ] (Approvals.pendingSessions model)
            , \_ -> Expect.equal (Just "approval-card-a1") (Approvals.firstPendingIn model "s1")
            , \_ -> Expect.equal (Just "approval-card-c1") (Approvals.firstPendingIn model "s3")
            ]
            ()
    ]
