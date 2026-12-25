module PiWebchat.Approvals exposing
    ( Model, Prompt, Kind(..), Decision(..), Target, Link(..), Msg(..)
    , init, clear, prompts, decodeEvent, setPrompts, update, subscriptions
    , Feed, feed, unlinked, pendingIn, pendingSessions, firstPendingIn, card
    , encodeDecision
    )

{-| pass-sandbox prompts in the chat feed.

Two sources, never mixed. The daemon's live mirror of the gate is the only
thing that can be answered: a warm-cache prompt gets Allow or Deny, a cold cache
an SSH command, built by the daemon, that the user runs in a terminal before
retrying. The browser never handles a passphrase. A session's history of
prompts lives in pi's session file, which the sandboxed agent can write, so a
history record is shown as a compact line and offers nothing to act on.


# State

@docs Model, Prompt, Kind, Decision, Target, Link, Msg, init, clear, prompts, decodeEvent, setPrompts, update, subscriptions


# View

@docs Feed, feed, unlinked, pendingIn, pendingSessions, firstPendingIn, card


# Wire

@docs encodeDecision

-}

import Html exposing (Html, article, button, code, div, p, pre, span, text)
import Html.Attributes exposing (attribute, class, disabled, id, title, type_)
import Html.Events exposing (onClick)
import Http
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import PiWebchat.Protocol exposing (ApprovalPhase(..), ApprovalRecord)
import Time


{-| Pending prompts, the ones with a decision in flight, failures by prompt,
answers given here that pi has not recorded yet, and the clock.
-}
type alias Model =
    { prompts : List Prompt
    , deciding : List String
    , errors : List ( String, String )
    , answered : List ( String, String )
    , now : Maybe Int
    , zone : Time.Zone
    }


{-| One prompt, as announced by the gate and linked to sessions by the daemon.
-}
type alias Prompt =
    { id : String
    , kind : Kind
    , scope : String
    , dir : String
    , entry : String
    , params : List Param
    , expiresAt : Int
    , createdAt : Int
    , targets : List Target
    , command : Maybe String
    }


{-| One labelled line of the gate's annotation.
-}
type alias Param =
    { label : String
    , value : String
    }


{-| A session the prompt is shown in, how it was linked, and how many sessions
share the pi process that matched.
-}
type alias Target =
    { session : String
    , link : Link
    , shared : Int
    }


{-| The session's pi process ran the command, an outer pi process did, or only
the session's working directory is in the scope.
-}
type Link
    = Process
    | Ancestor
    | InScope


{-| Whether the prompt can be approved or only explains a cold cache.
-}
type Kind
    = Approval
    | Cold


{-| The two answers the daemon accepts.
-}
type Decision
    = Allow
    | Deny


{-| Approval interactions.
-}
type Msg
    = Decide Prompt Decision
    | Decided String Decision (Result String ())
    | DismissError String
    | Tick Time.Posix
    | SetZone Time.Zone


{-| No prompts.
-}
init : Model
init =
    { prompts = [], deciding = [], errors = [], answered = [], now = Nothing, zone = Time.utc }


{-| No prompts, keeping the clock and time zone.
-}
clear : Model -> Model
clear model =
    { init | now = model.now, zone = model.zone }


{-| A one-second clock, only while a prompt is pending.
-}
subscriptions : Model -> Sub Msg
subscriptions model =
    if List.isEmpty model.prompts then
        Sub.none

    else
        Time.every 1000 Tick


{-| The pending prompts.
-}
prompts : Model -> List Prompt
prompts model =
    model.prompts


{-| Decode an `approvals` server event; any other event is `Nothing`.
-}
decodeEvent : Decode.Value -> Maybe (List Prompt)
decodeEvent value =
    Decode.decodeValue eventDecoder value
        |> Result.toMaybe
        |> Maybe.andThen identity


eventDecoder : Decoder (Maybe (List Prompt))
eventDecoder =
    Decode.field "t" Decode.string
        |> Decode.andThen
            (\t ->
                if t == "approvals" then
                    Decode.field "approvals" (Decode.list (Decode.maybe promptDecoder))
                        |> Decode.map (List.filterMap identity >> Just)

                else
                    Decode.succeed Nothing
            )


promptDecoder : Decoder Prompt
promptDecoder =
    Decode.map8
        (\promptId kind scope dir entry promptParams expiresAt createdAt ->
            { id = promptId
            , kind = kind
            , scope = scope
            , dir = dir
            , entry = entry
            , params = promptParams
            , expiresAt = expiresAt
            , createdAt = createdAt
            , targets = []
            , command = Nothing
            }
        )
        (Decode.field "id" Decode.string)
        (Decode.field "kind" kindDecoder)
        (Decode.field "scope" Decode.string)
        (Decode.field "dir" Decode.string)
        (Decode.field "entry" Decode.string)
        (Decode.field "params" (Decode.list paramDecoder))
        (Decode.field "expiresAt" Decode.int)
        (Decode.oneOf [ Decode.field "createdAt" Decode.int, Decode.succeed 0 ])
        |> Decode.andThen
            (\prompt ->
                Decode.oneOf [ Decode.field "targets" (Decode.list targetDecoder), Decode.succeed [] ]
                    |> Decode.map (\targets -> { prompt | targets = List.filterMap identity targets })
            )
        |> Decode.andThen
            (\prompt ->
                case prompt.kind of
                    Cold ->
                        Decode.field "command" Decode.string
                            |> Decode.map (\command -> { prompt | command = Just command })

                    Approval ->
                        Decode.succeed prompt
            )


targetDecoder : Decoder (Maybe Target)
targetDecoder =
    Decode.map3
        (\session link shared -> Maybe.map (\l -> { session = session, link = l, shared = shared }) link)
        (Decode.field "session" Decode.string)
        (Decode.field "link" Decode.string
            |> Decode.map
                (\link ->
                    case link of
                        "process" ->
                            Just Process

                        "ancestor" ->
                            Just Ancestor

                        "scope" ->
                            Just InScope

                        _ ->
                            Nothing
                )
        )
        (Decode.oneOf [ Decode.field "shared" Decode.int, Decode.succeed 1 ])


paramDecoder : Decoder Param
paramDecoder =
    Decode.map2 Param
        (Decode.field "label" Decode.string)
        (Decode.field "value" Decode.string)


kindDecoder : Decoder Kind
kindDecoder =
    Decode.string
        |> Decode.andThen
            (\kind ->
                case kind of
                    "approval" ->
                        Decode.succeed Approval

                    "cold" ->
                        Decode.succeed Cold

                    _ ->
                        Decode.fail ("unknown prompt kind: " ++ kind)
            )


{-| Replace the pending prompts with the daemon's list.
-}
setPrompts : List Prompt -> Model -> Model
setPrompts list model =
    let
        pending promptId =
            List.any (\prompt -> prompt.id == promptId) list
    in
    { model
        | prompts = list
        , deciding = List.filter pending model.deciding
        , errors = List.filter (Tuple.first >> pending) model.errors
    }


{-| Reduce an approval message; a decision becomes one POST with these headers.
-}
update : List Http.Header -> Msg -> Model -> ( Model, Cmd Msg )
update headers msg model =
    case msg of
        Decide prompt decision ->
            if List.member prompt.id model.deciding || not (allowed prompt decision) then
                ( model, Cmd.none )

            else
                ( { model
                    | deciding = prompt.id :: model.deciding
                    , errors = List.filter (\( promptId, _ ) -> promptId /= prompt.id) model.errors
                  }
                , decisionRequest headers prompt decision
                )

        Decided promptId decision (Ok ()) ->
            ( { model
                | deciding = List.filter ((/=) promptId) model.deciding
                , answered =
                    List.filterMap
                        (\prompt ->
                            if prompt.id == promptId then
                                Just ( promptId, answeredOutcome prompt decision )

                            else
                                Nothing
                        )
                        model.prompts
                        ++ model.answered
                        |> List.take 50
                , prompts = List.filter (\prompt -> prompt.id /= promptId) model.prompts
              }
            , Cmd.none
            )

        Decided promptId _ (Err err) ->
            ( { model
                | deciding = List.filter ((/=) promptId) model.deciding
                , errors = ( promptId, err ) :: List.filter (\( id, _ ) -> id /= promptId) model.errors
              }
            , Cmd.none
            )

        DismissError promptId ->
            ( { model | errors = List.filter (\( id, _ ) -> id /= promptId) model.errors }, Cmd.none )

        Tick time ->
            ( { model | now = Just (Time.posixToMillis time) }, Cmd.none )

        SetZone zone ->
            ( { model | zone = zone }, Cmd.none )


{-| A decision this page sent, in the words pi will record.
-}
answeredOutcome : Prompt -> Decision -> String
answeredOutcome prompt decision =
    case ( prompt.kind, decision ) of
        ( Cold, _ ) ->
            "dismissed"

        ( Approval, Allow ) ->
            "allowed"

        ( Approval, Deny ) ->
            "denied"


allowed : Prompt -> Decision -> Bool
allowed prompt decision =
    prompt.kind == Approval || decision == Deny


{-| The body of `POST /api/approval`.
-}
encodeDecision : Prompt -> Decision -> Encode.Value
encodeDecision prompt decision =
    Encode.object
        [ ( "scope", Encode.string prompt.scope )
        , ( "id", Encode.string prompt.id )
        , ( "decision"
          , Encode.string
                (case decision of
                    Allow ->
                        "allow"

                    Deny ->
                        "deny"
                )
          )
        ]


decisionRequest : List Http.Header -> Prompt -> Decision -> Cmd Msg
decisionRequest headers prompt decision =
    Http.request
        { method = "POST"
        , headers = headers
        , url = "/api/approval"
        , body = Http.jsonBody (encodeDecision prompt decision)
        , expect = Http.expectStringResponse (Decided prompt.id decision) decisionResult
        , timeout = Nothing
        , tracker = Nothing
        }


decisionResult : Http.Response String -> Result String ()
decisionResult response =
    case response of
        Http.GoodStatus_ _ _ ->
            Ok ()

        Http.BadStatus_ metadata body ->
            Err
                (Decode.decodeString (Decode.field "error" Decode.string) body
                    |> Result.withDefault ("Decision failed (HTTP " ++ String.fromInt metadata.statusCode ++ ").")
                )

        Http.BadUrl_ url ->
            Err ("Invalid approval URL: " ++ url)

        Http.Timeout_ ->
            Err "Approval request timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."



-- FEED


{-| What a session's transcript shows: a view for each history record, and
the live prompts shown here that it has no record of yet, by when they appeared.
-}
type alias Feed =
    { record : ApprovalRecord -> Html Msg
    , unrecorded : List ( Int, Html Msg )
    }


{-| The feed for one session, given the approval records in its transcript.
-}
feed : Model -> String -> List ApprovalRecord -> Feed
feed model sessionId records =
    let
        recorded prompt =
            List.any (\record -> isPending record && sameprompt record prompt) records
    in
    { record = viewRecord model sessionId records
    , unrecorded =
        model.prompts
            |> List.filter (\prompt -> shownIn sessionId prompt && not (recorded prompt))
            |> List.map (\prompt -> ( prompt.createdAt, card model (Just sessionId) prompt ))
    }


{-| Prompts linked to no session, for a page with no session open.
-}
unlinked : Model -> List (Html Msg)
unlinked model =
    model.prompts
        |> List.filter (\prompt -> List.isEmpty prompt.targets)
        |> List.map (card model Nothing)


{-| Pending prompts linked to a session.
-}
pendingIn : Model -> String -> Int
pendingIn model sessionId =
    List.length (List.filter (linkedTo sessionId) model.prompts)


{-| Every session with a pending prompt linked to it.
-}
pendingSessions : Model -> List String
pendingSessions model =
    List.foldl
        (\prompt sessions ->
            sessions ++ List.filter (\session -> not (List.member session sessions)) (List.map .session prompt.targets)
        )
        []
        model.prompts


{-| The element id of the first pending card in a session's feed.
-}
firstPendingIn : Model -> String -> Maybe String
firstPendingIn model sessionId =
    model.prompts
        |> List.filter (shownIn sessionId)
        |> List.sortBy .createdAt
        |> List.head
        |> Maybe.map cardId


linkedTo : String -> Prompt -> Bool
linkedTo sessionId prompt =
    List.any (\target -> target.session == sessionId) prompt.targets


shownIn : String -> Prompt -> Bool
shownIn sessionId prompt =
    List.isEmpty prompt.targets || linkedTo sessionId prompt


isPending : ApprovalRecord -> Bool
isPending record =
    case record.phase of
        RecordPending _ ->
            True

        RecordResolved _ ->
            False


sameprompt : ApprovalRecord -> Prompt -> Bool
sameprompt record prompt =
    record.id == prompt.id && record.scope == prompt.scope


cardId : Prompt -> String
cardId prompt =
    "approval-card-" ++ prompt.id


{-| A history record. While the live mirror still holds the prompt, its first
record shows the live card in its place; a resolution is shown on that same
line, so a prompt reads as one entry in the transcript.
-}
viewRecord : Model -> String -> List ApprovalRecord -> ApprovalRecord -> Html Msg
viewRecord model sessionId records record =
    let
        firstPending =
            List.filter (\other -> isPending other && other.id == record.id && other.scope == record.scope) records
                |> List.head

        resolution =
            records
                |> List.filterMap
                    (\other ->
                        case other.phase of
                            RecordResolved outcome ->
                                if other.id == record.id && other.scope == record.scope then
                                    Just ( outcome, other.timestamp )

                                else
                                    Nothing

                            RecordPending _ ->
                                Nothing
                    )
                |> List.reverse
                |> List.head
    in
    case record.phase of
        RecordPending pending ->
            if firstPending /= Just record then
                text ""

            else
                case List.filter (\prompt -> sameprompt record prompt && shownIn sessionId prompt) model.prompts of
                    prompt :: _ ->
                        card model (Just sessionId) prompt

                    [] ->
                        viewSettled model pending (settledAs model record resolution)

        RecordResolved outcome ->
            if firstPending == Nothing then
                viewSettled model
                    { kind = "approval", entry = "", dir = "", action = Nothing, link = "process" }
                    ( outcome, record.timestamp )

            else
                text ""


settledAs : Model -> ApprovalRecord -> Maybe ( String, Maybe Int ) -> ( String, Maybe Int )
settledAs model record resolution =
    case resolution of
        Just settled ->
            settled

        Nothing ->
            case List.filter (\( promptId, _ ) -> promptId == record.id) model.answered of
                ( _, outcome ) :: _ ->
                    ( outcome, Nothing )

                [] ->
                    ( "closed", Nothing )


viewSettled : Model -> { kind : String, entry : String, dir : String, action : Maybe String, link : String } -> ( String, Maybe Int ) -> Html Msg
viewSettled model pending ( outcome, at ) =
    div
        [ class ("approval-record approval-record-" ++ outcomeClass outcome)
        , classIf (pending.kind == "cold") "approval-record-cold"
        , attribute "aria-label" "Approval record"
        , title pending.dir
        ]
        [ span [ class "approval-record-icon", attribute "aria-hidden" "true" ] [ text "🔑" ]
        , span [ class "approval-record-title" ]
            [ text
                (if pending.kind == "cold" then
                    "Unlock needed"

                 else
                    "Key approval"
                )
            ]
        , if String.isEmpty pending.entry then
            text ""

          else
            span [ class "approval-record-entry" ] [ text pending.entry ]
        , span [ class "approval-record-outcome" ] [ text (outcomeLabel outcome) ]
        , case at of
            Just millis ->
                span [ class "approval-record-time" ] [ text (clock model.zone millis) ]

            Nothing ->
                text ""
        , case pending.action of
            Just action ->
                span [ class "approval-record-action" ] [ text action ]

            Nothing ->
                text ""
        ]


classIf : Bool -> String -> Html.Attribute msg
classIf on name =
    class
        (if on then
            name

         else
            ""
        )


outcomeLabel : String -> String
outcomeLabel outcome =
    case outcome of
        "allowed" ->
            "Allowed"

        "denied" ->
            "Denied"

        "dismissed" ->
            "Dismissed"

        "expired" ->
            "Expired"

        "unlocked" ->
            "Unlocked"

        "withdrawn" ->
            "Withdrawn"

        _ ->
            "No longer pending"


outcomeClass : String -> String
outcomeClass outcome =
    case outcome of
        "allowed" ->
            "allowed"

        "unlocked" ->
            "allowed"

        "denied" ->
            "denied"

        _ ->
            "closed"


clock : Time.Zone -> Int -> String
clock zone millis =
    let
        posix =
            Time.millisToPosix millis

        two n =
            String.padLeft 2 '0' (String.fromInt n)
    in
    two (Time.toHour zone posix) ++ ":" ++ two (Time.toMinute zone posix)


{-| A live, answerable prompt, as shown in the feed of the given session.
-}
card : Model -> Maybe String -> Prompt -> Html Msg
card model sessionId prompt =
    let
        busy =
            List.member prompt.id model.deciding

        error =
            List.filter (\( promptId, _ ) -> promptId == prompt.id) model.errors
                |> List.head
                |> Maybe.map Tuple.second
    in
    case prompt.kind of
        Approval ->
            article
                [ class "approval approval-live approval-warm"
                , id (cardId prompt)
                , attribute "aria-label" "Approval request"
                ]
                [ viewHeading "Approve key use" model.now prompt
                , viewLink sessionId prompt
                , viewAnnotation prompt
                , div [ class "approval-actions" ]
                    [ button
                        [ class "button approval-allow"
                        , type_ "button"
                        , onClick (Decide prompt Allow)
                        , disabled busy
                        ]
                        [ text "Allow" ]
                    , button
                        [ class "button danger approval-deny"
                        , type_ "button"
                        , onClick (Decide prompt Deny)
                        , disabled busy
                        ]
                        [ text "Deny" ]
                    ]
                , viewError prompt error
                ]

        Cold ->
            let
                commandId =
                    "approval-command-" ++ prompt.id
            in
            article
                [ class "approval approval-live approval-cold"
                , id (cardId prompt)
                , attribute "role" "alert"
                , attribute "aria-label" "Unlock needed"
                ]
                [ div [ class "approval-unlock-heading" ]
                    [ span [ class "approval-unlock-icon", attribute "aria-hidden" "true" ] [ text "🔑" ]
                    , span [ class "approval-title" ] [ text "Unlock needed" ]
                    , span [ class "approval-unlock-entry" ] [ text prompt.entry ]
                    , viewExpiry model.now prompt.expiresAt
                    ]
                , span [ class "approval-scope" ] [ text prompt.dir ]
                , viewLink sessionId prompt
                , pre [ class "approval-command", id commandId, attribute "tabindex" "0" ]
                    [ code [] [ text (Maybe.withDefault "" prompt.command) ] ]
                , div [ class "approval-actions" ]
                    [ button
                        [ class "button primary approval-copy"
                        , type_ "button"
                        , attribute "data-copy-target" commandId
                        ]
                        [ text "Copy command" ]
                    , button
                        [ class "button approval-dismiss"
                        , type_ "button"
                        , onClick (Decide prompt Deny)
                        , disabled busy
                        ]
                        [ text "Dismiss" ]
                    ]
                , p [ class "approval-help" ]
                    [ text "The key cache is cold, so the browser cannot approve this. Run the command in a terminal, enter the passphrase there, then retry the read." ]
                , viewAnnotation prompt
                , viewError prompt error
                ]


{-| How the prompt came to be in this feed, when it is not simply this session's own.
-}
viewLink : Maybe String -> Prompt -> Html Msg
viewLink sessionId prompt =
    let
        target =
            List.filter (\candidate -> Just candidate.session == sessionId) prompt.targets
                |> List.head

        note =
            case target of
                Just { link, shared } ->
                    case link of
                        Process ->
                            if shared > 1 then
                                Just ( "shared", "From this session's pi process, which " ++ String.fromInt shared ++ " sessions share" )

                            else
                                Nothing

                        Ancestor ->
                            Just ( "ancestor", "From a pi process this session started" )

                        InScope ->
                            Just ( "unattributed", "Unattributed: no session's pi process asked; shown because this session works in " ++ prompt.dir )

                Nothing ->
                    Just ( "unlinked", "Not linked to any session" )
    in
    case note of
        Just ( kind, words ) ->
            span [ class ("approval-link approval-link-" ++ kind) ] [ text words ]

        Nothing ->
            text ""


viewError : Prompt -> Maybe String -> Html Msg
viewError prompt maybeError =
    case maybeError of
        Just err ->
            div [ class "approval-error", attribute "role" "alert" ]
                [ span [] [ text err ]
                , button [ class "button", type_ "button", onClick (DismissError prompt.id) ] [ text "Dismiss" ]
                ]

        Nothing ->
            text ""


viewHeading : String -> Maybe Int -> Prompt -> Html Msg
viewHeading heading now prompt =
    div [ class "approval-heading" ]
        [ span [ class "approval-title" ] [ text heading ]
        , if String.isEmpty prompt.entry then
            text ""

          else
            span [ class "approval-entry" ] [ text prompt.entry ]
        , span [ class "approval-scope" ] [ text prompt.dir ]
        , viewExpiry now prompt.expiresAt
        ]


viewExpiry : Maybe Int -> Int -> Html Msg
viewExpiry maybeNow expiresAt =
    case maybeNow of
        Just now ->
            span [ class "approval-expiry" ] [ text ("expires in " ++ countdown (expiresAt - now)) ]

        Nothing ->
            text ""


countdown : Int -> String
countdown millis =
    let
        seconds =
            max 0 millis // 1000
    in
    String.fromInt (seconds // 60) ++ ":" ++ String.padLeft 2 '0' (String.fromInt (modBy 60 seconds))


viewAnnotation : Prompt -> Html Msg
viewAnnotation prompt =
    if List.isEmpty prompt.params then
        text ""

    else
        div [ class "approval-annotation" ] (List.map viewParam prompt.params)


viewParam : Param -> Html Msg
viewParam param =
    div [ class ("approval-param approval-param-" ++ param.label) ]
        [ span [ class "approval-param-label" ] [ text param.label ]
        , span [ class "approval-param-value" ]
            (if param.label == "because" then
                [ span [ class "approval-claim" ] [ text "agent's claim" ]
                , span [ class "approval-param-text" ] [ text param.value ]
                ]

             else
                [ span [ class "approval-param-text" ] [ text param.value ] ]
            )
        ]
