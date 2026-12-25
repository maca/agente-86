module PiWebchat.Transcript exposing
    ( Approvals
    , Msg(..)
    , view
    )

{-| Session transcript rendering.

# View

@docs Approvals, Msg, view

-}

import Html exposing (Html, details, div, img, pre, span, summary, text)
import Html.Attributes exposing (alt, class, property, src)
import Html.Lazy exposing (lazy)
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.Approvals as Approvals
import PiWebchat.Files as Files
import PiWebchat.Markdown as Markdown
import PiWebchat.Protocol exposing
    ( ApprovalRecord
    , Block(..)
    , Message(..)
    , QueueItem
    , QueueItemStatus(..)
    , QueueMode(..)
    , ToolState
    , ToolStatus(..)
    )
import PiWebchat.Session as Session


{-| Transcript actions stay separate until the application maps them.
-}
type Msg
    = ApprovalMsg Approvals.Msg
    | FileMsg Files.Msg


{-| Where pass-sandbox prompts go: each history record at its place in the
transcript, and live prompts that have no record here by the time they appeared.
-}
type alias Approvals =
    { record : ApprovalRecord -> Html Approvals.Msg
    , unrecorded : List ( Int, Html Approvals.Msg )
    }


{-| Render committed messages, the streaming partial, and tools not already in the transcript.
-}
view : Bool -> Bool -> Approvals -> Files.Model -> Session.Session -> Html Msg
view thinkingExpanded toolsExpanded approvals files session =
    let
        messages =
            Session.messages session

        partial =
            Session.partial session

        contextMessages =
            case partial of
                Just message ->
                    messages ++ [ message ]

                Nothing ->
                    messages

        represented =
            representedToolIds contextMessages

        liveTools =
            Session.tools session
                |> List.filter (\tool -> not (List.member tool.toolCallId represented))
                |> List.map
                    (\tool ->
                        Files.card (Session.id session) toolsExpanded tool
                            (findToolResult tool.toolCallId contextMessages)
                            (findArguments tool.toolCallId contextMessages)
                            files
                            |> Html.map FileMsg
                    )
    in
    div [ class "transcript" ]
        [ div [ class "messages" ]
            (interleave
                (List.sortBy Tuple.first approvals.unrecorded
                    |> List.map (Tuple.mapSecond (Html.map ApprovalMsg))
                )
                (List.indexedMap
                    (\index message ->
                        ( messageTimestamp message
                        , messageView approvals.record thinkingExpanded toolsExpanded False files session contextMessages index message
                        )
                    )
                    messages
                )
            )
        , case partial of
            Just message ->
                div [ class "partial-message" ]
                    [ div [ class "partial-label" ] [ text "Streaming" ]
                    , messageView approvals.record thinkingExpanded toolsExpanded True files session contextMessages
                        (List.length messages)
                        message
                    ]

            Nothing ->
                text ""
        , div [ class "live-tools" ] liveTools
        , queueView session
        ]


{-| Places each timed item before the first message that is later than it. A
message without a timestamp keeps its place among its neighbours.
-}
interleave : List ( Int, Html msg ) -> List ( Maybe Int, Html msg ) -> List (Html msg)
interleave timed messages =
    case messages of
        [] ->
            List.map Tuple.second timed

        ( Just at, html ) :: rest ->
            let
                ( before, after ) =
                    List.partition (\( itemAt, _ ) -> itemAt < at) timed
            in
            List.map Tuple.second before ++ html :: interleave after rest

        ( Nothing, html ) :: rest ->
            html :: interleave timed rest


messageTimestamp : Message -> Maybe Int
messageTimestamp message =
    case message of
        UserMessage m ->
            m.timestamp

        AssistantMessage m ->
            m.timestamp

        ToolResultMessage m ->
            m.timestamp

        BashExecutionMessage m ->
            m.timestamp

        CustomMessage m ->
            m.timestamp

        CompactionSummaryMessage m ->
            m.timestamp

        BranchSummaryMessage m ->
            m.timestamp

        SystemMessage m ->
            m.timestamp

        ApprovalRecordMessage m ->
            m.timestamp

        OtherMessage _ ->
            Nothing


queueView : Session.Session -> Html msg
queueView session =
    let
        items =
            Session.queue session
                |> List.sortBy .order
    in
    if List.isEmpty items then
        text ""

    else
        div [ class "queued-messages" ]
            [ div [ class "queued-heading" ]
                [ text ("Queued messages (" ++ String.fromInt (List.length items) ++ ")") ]
            , div [ class "queued-list" ] (List.map queueItemView items)
            ]


queueItemView : QueueItem -> Html msg
queueItemView item =
    div
        [ class
            ("queued-message queue-mode-"
                ++ queueModeClass item.mode
                ++ " queue-status-"
                ++ queueStatusClass item.status
            )
        ]
        ([ div [ class "queued-message-header" ]
            [ span [ class "queued-mode-label" ] [ text (queueModeLabel item.mode) ]
            , span [ class "queued-status-label" ] [ text (queueStatusLabel item.status) ]
            ]
         , div [ class "queued-text" ] [ text item.text ]
         ]
            ++ (case item.error of
                    Just errorText ->
                        if String.isEmpty errorText then
                            []

                        else
                            [ div [ class "queued-error" ] [ text errorText ] ]

                    Nothing ->
                        []
               )
        )


queueModeLabel : QueueMode -> String
queueModeLabel mode =
    case mode of
        QueueSteer ->
            "Steer"

        QueueFollowUp ->
            "Follow-up"


queueModeClass : QueueMode -> String
queueModeClass mode =
    case mode of
        QueueSteer ->
            "steer"

        QueueFollowUp ->
            "follow-up"


queueStatusLabel : QueueItemStatus -> String
queueStatusLabel status =
    case status of
        QueueQueued ->
            "Queued"

        QueueFailed ->
            "Failed"


queueStatusClass : QueueItemStatus -> String
queueStatusClass status =
    case status of
        QueueQueued ->
            "queued"

        QueueFailed ->
            "failed"


messageView : (ApprovalRecord -> Html Approvals.Msg) -> Bool -> Bool -> Bool -> Files.Model -> Session.Session -> List Message -> Int -> Message -> Html Msg
messageView approvalRecord thinkingExpanded toolsExpanded isPartial files session contextMessages index message =
    case message of
        UserMessage user ->
            div [ class "message user-message" ]
                [ div [ class "message-label" ] [ text "You" ]
                , userContent user.content
                ]

        AssistantMessage assistant ->
            div [ class "message assistant-message" ]
                ([ div [ class "message-label" ] [ text "Assistant" ] ]
                    ++ List.map
                        (assistantBlock thinkingExpanded toolsExpanded isPartial files session contextMessages)
                        assistant.content
                    ++ assistantError assistant.errorMessage
                )

        ToolResultMessage result ->
            if hasToolCall result.toolCallId contextMessages then
                text ""

            else
                let
                    fallbackStatus =
                        if result.isError then
                            ToolError

                        else
                            ToolDone

                    state =
                        stateForCall result.toolCallId result.toolName fallbackStatus session
                in
                Files.card (Session.id session) toolsExpanded state (Just message)
                    (findArguments result.toolCallId contextMessages)
                    files
                    |> Html.map FileMsg

        BashExecutionMessage bash ->
            let
                state =
                    { toolCallId = "bash-" ++ String.fromInt index
                    , toolName = "bash"
                    , status = ToolDone
                    , partial = Nothing
                    , startedAt = 0
                    , durationMs = Nothing
                    }
            in
            Files.card (Session.id session) toolsExpanded state (Just message) Nothing files
                |> Html.map FileMsg

        CustomMessage custom ->
            if custom.display then
                div [ class "message custom-message" ]
                    ([ div [ class "message-label" ] [ text custom.customType ] ]
                        ++ List.map
                            (assistantBlock thinkingExpanded toolsExpanded False files session contextMessages)
                            custom.content
                    )

            else
                text ""

        CompactionSummaryMessage compaction ->
            div [ class "message compaction-message" ]
                [ div [ class "message-label" ] [ text "Compaction" ]
                , div [ class "summary-text" ] [ text compaction.summary ]
                ]

        BranchSummaryMessage branch ->
            div [ class "message branch-message" ]
                [ div [ class "message-label" ] [ text "Branch" ]
                , div [ class "summary-text" ] [ text branch.summary ]
                ]

        SystemMessage system ->
            div [ class "message system-message" ]
                [ div [ class "message-label" ] [ text "System" ]
                , plainContent system.content
                ]

        ApprovalRecordMessage record ->
            Html.map ApprovalMsg (approvalRecord record)

        OtherMessage other ->
            div [ class "message other-message" ]
                [ div [ class "message-label" ] [ text other.role ]
                , pre [ class "raw-json" ] [ text (Encode.encode 0 other.raw) ]
                ]


assistantBlock : Bool -> Bool -> Bool -> Files.Model -> Session.Session -> List Message -> Block -> Html Msg
assistantBlock thinkingExpanded toolsExpanded isPartial files session contextMessages block =
    case block of
        Text content ->
            div [ class "assistant-text" ] [ lazy Markdown.toHtml content ]

        Thinking thinking ->
            details [ class "thinking-block", property "open" (Encode.bool thinkingExpanded) ]
                [ summary [] [ text (if thinking.redacted then "Redacted thinking" else "Thinking") ]
                , div [ class "thinking-content" ] [ text thinking.text ]
                ]

        ToolCall call ->
            let
                result =
                    findToolResult call.id contextMessages

                fallbackStatus =
                    case result of
                        Just (ToolResultMessage toolResult) ->
                            if toolResult.isError then
                                ToolError

                            else
                                ToolDone

                        _ ->
                            if isPartial then
                                ToolRunning

                            else
                                ToolDone

                state =
                    stateForCall call.id call.name fallbackStatus session
            in
            Files.card (Session.id session) toolsExpanded state result (Just call.arguments) files
                |> Html.map FileMsg

        Image image ->
            imageView image

        UnknownBlock value ->
            div [ class "raw-block" ]
                [ pre [ class "raw-json" ] [ text (Encode.encode 0 value) ] ]


userContent : List Block -> Html msg
userContent blocks =
    div [ class "user-content" ] (List.map userBlock blocks)


plainContent : List Block -> Html msg
plainContent blocks =
    div [ class "plain-content" ] (List.map userBlock blocks)


userBlock : Block -> Html msg
userBlock block =
    case block of
        Text content ->
            div [ class "user-text" ] [ text content ]

        Thinking thinking ->
            div [ class "user-text" ] [ text thinking.text ]

        ToolCall call ->
            div [ class "raw-block" ]
                [ pre [ class "raw-json" ]
                    [ text (call.name ++ " " ++ Encode.encode 0 call.arguments) ]
                ]

        Image image ->
            imageView image

        UnknownBlock value ->
            div [ class "raw-block" ]
                [ pre [ class "raw-json" ] [ text (Encode.encode 0 value) ] ]


imageView : { mimeType : String, data : String } -> Html msg
imageView image =
    img
        [ class "message-image"
        , src ("data:" ++ image.mimeType ++ ";base64," ++ image.data)
        , alt "Embedded image"
        ]
        []


assistantError : Maybe String -> List (Html msg)
assistantError maybeError =
    case maybeError of
        Just errorMessage ->
            [ div [ class "message-error" ] [ text errorMessage ] ]

        Nothing ->
            []


stateForCall : String -> String -> ToolStatus -> Session.Session -> ToolState
stateForCall id name status session =
    case Session.toolFor id session of
        Just state ->
            state

        Nothing ->
            { toolCallId = id
            , toolName = name
            , status = status
            , partial = Nothing
            , startedAt = 0
            , durationMs = Nothing
            }


hasToolCall : String -> List Message -> Bool
hasToolCall id messages =
    List.any (\message -> List.member id (messageToolCallIds message)) messages


messageToolCallIds : Message -> List String
messageToolCallIds message =
    case message of
        AssistantMessage assistant ->
            toolCallIds assistant.content

        CustomMessage custom ->
            if custom.display then
                toolCallIds custom.content

            else
                []

        _ ->
            []


findToolResult : String -> List Message -> Maybe Message
findToolResult id messages =
    List.foldl
        (\message found ->
            case found of
                Just _ ->
                    found

                Nothing ->
                    case message of
                        ToolResultMessage result ->
                            if result.toolCallId == id then
                                Just message

                            else
                                Nothing

                        _ ->
                            Nothing
        )
        Nothing
        messages


findArguments : String -> List Message -> Maybe Decode.Value
findArguments id messages =
    messages
        |> List.filterMap (messageArguments id)
        |> List.head


messageArguments : String -> Message -> Maybe Decode.Value
messageArguments id message =
    blocksOf message
        |> List.filterMap (blockArgument id)
        |> List.head


blockArgument : String -> Block -> Maybe Decode.Value
blockArgument id block =
    case block of
        ToolCall call ->
            if call.id == id then
                Just call.arguments

            else
                Nothing

        _ ->
            Nothing


blocksOf : Message -> List Block
blocksOf message =
    case message of
        UserMessage user ->
            user.content

        AssistantMessage assistant ->
            assistant.content

        ToolResultMessage result ->
            result.content

        CustomMessage custom ->
            custom.content

        SystemMessage system ->
            system.content

        _ ->
            []


representedToolIds : List Message -> List String
representedToolIds messages =
    List.foldl
        (\message ids -> ids ++ messageToolIds message)
        []
        messages


messageToolIds : Message -> List String
messageToolIds message =
    let
        resultIds =
            case message of
                ToolResultMessage result ->
                    [ result.toolCallId ]

                _ ->
                    []
    in
    messageToolCallIds message ++ resultIds


toolCallIds : List Block -> List String
toolCallIds blocks =
    blocks
        |> List.filterMap
            (\block ->
                case block of
                    ToolCall call ->
                        Just call.id

                    _ ->
                        Nothing
            )
