module PiWebchat.Tool exposing (card, cardWithArgs)

{-| Tool call and result cards.


# Cards

@docs card, cardWithArgs

-}

import Html exposing (Html, details, div, img, pre, span, summary, text)
import Html.Attributes exposing (alt, class, property, src)
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.Ansi as Ansi
import PiWebchat.Diff as Diff
import PiWebchat.Highlight as Highlight
import PiWebchat.Protocol exposing (Block(..), Message(..), ToolState, ToolStatus(..))


{-| Render a collapsed card without call arguments.
-}
card : ToolState -> Maybe Message -> Html msg
card state resultMessage =
    cardWithArgs False state resultMessage Nothing


{-| Render a card with output expansion and optional tool-call arguments.
-}
cardWithArgs : Bool -> ToolState -> Maybe Message -> Maybe Decode.Value -> Html msg
cardWithArgs expanded state resultMessage arguments =
    let
        data =
            makeCardData state resultMessage arguments
    in
    details
        [ class
            ("tool-card"
                ++ (if data.isError then
                        " tool-error"

                    else
                        ""
                   )
            )
        , property "open" (Encode.bool expanded)
        ]
        [ summary [ class "tool-summary" ]
            [ span [ class "tool-name" ] [ text data.name ]
            , span [ class "tool-status" ] [ text data.statusLabel ]
            , if data.state.status == ToolRunning then
                span [ class "tool-spinner" ] [ text "Working…" ]

              else
                text ""
            , case argumentsSummary data.arguments of
                Just argumentsText ->
                    span [ class "tool-args" ] [ text argumentsText ]

                Nothing ->
                    text ""
            ]
        , div [ class "tool-body" ] (toolBody data)
        ]


type alias MessageData =
    { toolName : Maybe String
    , content : List Block
    , details : Maybe Decode.Value
    , isError : Bool
    , command : Maybe String
    , output : Maybe String
    , exitCode : Maybe Int
    , cancelled : Bool
    }


type alias CardData =
    { kind : String
    , name : String
    , state : ToolState
    , result : MessageData
    , arguments : Maybe Decode.Value
    , output : String
    , code : String
    , command : Maybe String
    , path : Maybe String
    , language : Maybe String
    , oldText : Maybe String
    , newText : Maybe String
    , diff : Maybe String
    , lineStart : Int
    , isError : Bool
    , statusLabel : String
    }


emptyMessageData : MessageData
emptyMessageData =
    { toolName = Nothing
    , content = []
    , details = Nothing
    , isError = False
    , command = Nothing
    , output = Nothing
    , exitCode = Nothing
    , cancelled = False
    }


messageData : Maybe Message -> MessageData
messageData maybeMessage =
    case maybeMessage of
        Just (ToolResultMessage result) ->
            { emptyMessageData
                | toolName = Just result.toolName
                , content = result.content
                , details = result.details
                , isError = result.isError
                , output = Just (blocksText result.content)
                , exitCode =
                    firstJust
                        [ detailInt "exitCode" result.details
                        , detailInt "exit_code" result.details
                        ]
            }

        Just (BashExecutionMessage bash) ->
            { emptyMessageData
                | toolName = Just "bash"
                , content = [ Text bash.output ]
                , command = Just bash.command
                , output = Just bash.output
                , exitCode = bash.exitCode
                , cancelled = bash.cancelled
                , isError =
                    bash.cancelled
                        || (bash.exitCode
                                |> Maybe.map (\exitCode -> exitCode /= 0)
                                |> Maybe.withDefault False
                           )
            }

        _ ->
            emptyMessageData


makeCardData : ToolState -> Maybe Message -> Maybe Decode.Value -> CardData
makeCardData state resultMessage arguments =
    let
        result =
            messageData resultMessage

        requestedName =
            if String.isEmpty state.toolName then
                Maybe.withDefault "tool" result.toolName

            else
                state.toolName

        name =
            if String.isEmpty requestedName then
                "tool"

            else
                requestedName

        path =
            firstJust
                [ detailString "path" result.details
                , detailString "path" arguments
                , detailString "filePath" result.details
                , detailString "filePath" arguments
                , detailString "file" result.details
                , detailString "file" arguments
                ]

        output =
            firstJust
                [ nonEmpty result.output
                , nonEmpty (detailString "output" result.details)
                , nonEmpty state.partial
                , nonEmpty (Just (blocksText result.content))
                ]
                |> Maybe.withDefault ""

        partialCode =
            if state.status == ToolRunning then
                nonEmpty state.partial

            else
                Nothing

        code =
            firstJust
                [ partialCode
                , nonEmpty (detailString "content" result.details)
                , nonEmpty (detailString "content" arguments)
                , nonEmpty (detailString "newText" result.details)
                , nonEmpty (detailString "newText" arguments)
                , nonEmpty result.output
                , nonEmpty state.partial
                ]
                |> Maybe.withDefault ""

        language =
            firstJust
                [ nonEmpty (detailString "language" result.details)
                , nonEmpty (detailString "language" arguments)
                , nonEmpty (detailString "lang" result.details)
                , nonEmpty (detailString "lang" arguments)
                , languageFromPath path
                ]

        lineStart =
            firstJust
                [ detailInt "lineStart" result.details
                , detailInt "lineStart" arguments
                , detailInt "startLine" result.details
                , detailInt "startLine" arguments
                , detailInt "line" result.details
                , detailInt "line" arguments
                ]
                |> Maybe.withDefault 1

        isError =
            state.status == ToolError || result.isError

        statusLabel =
            case ( result.cancelled, isError, state.status ) of
                ( True, _, _ ) ->
                    "cancelled"

                ( _, True, _ ) ->
                    "error"

                ( _, False, ToolRunning ) ->
                    "running"

                ( _, False, ToolDone ) ->
                    case result.exitCode of
                        Just exitCode ->
                            "exit " ++ String.fromInt exitCode

                        Nothing ->
                            "done"

                ( _, False, ToolError ) ->
                    "error"
    in
    { kind = String.toLower name
    , name = name
    , state = state
    , result = result
    , arguments = arguments
    , output = output
    , code = code
    , command = firstJust [ result.command, detailString "command" result.details, detailString "command" arguments ]
    , path = path
    , language = language
    , oldText =
        firstJust
            [ detailString "oldText" result.details
            , detailString "oldText" arguments
            , detailString "oldContent" result.details
            , detailString "oldContent" arguments
            ]
    , newText =
        firstJust
            [ detailString "newText" result.details
            , detailString "newText" arguments
            , detailString "newContent" result.details
            , detailString "newContent" arguments
            ]
    , diff = firstJust [ detailString "diff" result.details, detailString "diff" arguments ]
    , lineStart = lineStart
    , isError = isError
    , statusLabel = statusLabel
    }


toolBody : CardData -> List (Html msg)
toolBody data =
    case data.kind of
        "bash" ->
            [ bashBody data ]

        "edit" ->
            [ editBody data ]

        "write" ->
            [ writeBody data ]

        "read" ->
            [ readBody data ]

        _ ->
            [ genericBody data ]


bashBody : CardData -> Html msg
bashBody data =
    div [ class "tool-bash" ]
        (pathView data.path
            ++ [ div [ class "tool-command" ] [ text (Maybe.withDefault "" data.command) ]
               , outputView data
               , metaView data
               ]
        )


editBody : CardData -> Html msg
editBody data =
    div [ class "tool-edit" ]
        (pathView data.path
            ++ (case data.diff of
                    Just diffText ->
                        [ div [ class "tool-diff" ] [ Diff.viewFor data.path diffText ] ]

                    Nothing ->
                        case ( data.oldText, data.newText ) of
                            ( Nothing, Nothing ) ->
                                [ outputView data ]

                            _ ->
                                [ div [ class "diff-fallback" ]
                                    [ diffSide Diff.Old "Old" data.language data.oldText
                                    , diffSide Diff.New "New" data.language data.newText
                                    ]
                                ]
               )
        )


writeBody : CardData -> Html msg
writeBody data =
    div [ class "tool-write" ]
        (pathView data.path
            ++ [ div [ class "tool-code" ]
                    [ Highlight.block (Maybe.withDefault "text" data.language) data.code ]
               ]
        )


readBody : CardData -> Html msg
readBody data =
    div [ class "tool-read" ]
        (pathView data.path
            ++ [ div [ class "read-code" ]
                    [ pre [ class "line-numbers" ]
                        [ text (lineNumberGutter (max 1 data.lineStart) data.code) ]
                    , Highlight.block (Maybe.withDefault "text" data.language) data.code
                    ]
               ]
        )


genericBody : CardData -> Html msg
genericBody data =
    div [ class "tool-generic" ]
        (argumentsView data.arguments ++ [ outputView data ])


outputView : CardData -> Html msg
outputView data =
    div [ class "tool-output" ]
        (case data.state.status of
            ToolRunning ->
                case nonEmpty data.state.partial of
                    Just partial ->
                        [ Ansi.toHtml partial ]

                    Nothing ->
                        contentOutput data

            _ ->
                contentOutput data
        )


contentOutput : CardData -> List (Html msg)
contentOutput data =
    case data.result.content of
        [] ->
            [ Ansi.toHtml data.output ]

        blocks ->
            List.map contentBlockView blocks


contentBlockView : Block -> Html msg
contentBlockView block =
    case block of
        Text content ->
            div [ class "tool-text" ] [ Ansi.toHtml content ]

        Thinking thinking ->
            div [ class "tool-thinking" ] [ text thinking.text ]

        ToolCall call ->
            pre [ class "tool-arguments" ]
                [ text (call.name ++ " " ++ Encode.encode 0 call.arguments) ]

        Image image ->
            img
                [ class "tool-image"
                , src ("data:" ++ image.mimeType ++ ";base64," ++ image.data)
                , alt "Tool output image"
                ]
                []

        UnknownBlock value ->
            pre [ class "raw-json" ] [ text (Encode.encode 0 value) ]


metaView : CardData -> Html msg
metaView data =
    div [ class "tool-meta" ]
        [ span [] [ text ("Status: " ++ data.statusLabel) ]
        , case data.result.exitCode of
            Just exitCode ->
                span [ class "tool-exit-code" ] [ text ("Exit code: " ++ String.fromInt exitCode) ]

            Nothing ->
                text ""
        ]


diffSide : Diff.Side -> String -> Maybe String -> Maybe String -> Html msg
diffSide whichSide sideLabel language maybeText =
    div [ class "diff-side" ]
        [ span [ class "diff-label" ] [ text sideLabel ]
        , Diff.side whichSide (Maybe.withDefault "" language) (Maybe.withDefault "" maybeText)
        ]


pathView : Maybe String -> List (Html msg)
pathView maybePath =
    case maybePath of
        Just path ->
            [ div [ class "tool-path" ] [ text ("Path: " ++ path) ] ]

        Nothing ->
            []


argumentsView : Maybe Decode.Value -> List (Html msg)
argumentsView maybeArguments =
    case maybeArguments of
        Just arguments ->
            [ div [ class "tool-arguments-label" ] [ text "Arguments" ]
            , pre [ class "tool-arguments" ] [ text (Encode.encode 0 arguments) ]
            ]

        Nothing ->
            []


argumentsSummary : Maybe Decode.Value -> Maybe String
argumentsSummary maybeArguments =
    Maybe.map (\arguments -> truncate 160 (Encode.encode 0 arguments)) maybeArguments


blocksText : List Block -> String
blocksText blocks =
    blocks
        |> List.map blockText
        |> String.join "\n"


blockText : Block -> String
blockText block =
    case block of
        Text content ->
            content

        Thinking thinking ->
            thinking.text

        ToolCall call ->
            call.name ++ " " ++ Encode.encode 0 call.arguments

        Image _ ->
            ""

        UnknownBlock value ->
            Encode.encode 0 value


detailString : String -> Maybe Decode.Value -> Maybe String
detailString field maybeDetails =
    case maybeDetails of
        Just detailsValue ->
            case Decode.decodeValue (Decode.field field Decode.string) detailsValue of
                Ok result ->
                    Just result

                Err _ ->
                    Nothing

        Nothing ->
            Nothing


detailInt : String -> Maybe Decode.Value -> Maybe Int
detailInt field maybeDetails =
    case maybeDetails of
        Just detailsValue ->
            case Decode.decodeValue (Decode.field field Decode.int) detailsValue of
                Ok result ->
                    Just result

                Err _ ->
                    Nothing

        Nothing ->
            Nothing


firstJust : List (Maybe a) -> Maybe a
firstJust items =
    List.foldl
        (\item found ->
            case found of
                Just _ ->
                    found

                Nothing ->
                    item
        )
        Nothing
        items


nonEmpty : Maybe String -> Maybe String
nonEmpty maybeText =
    case maybeText of
        Just value ->
            if String.isEmpty value then
                Nothing

            else
                Just value

        Nothing ->
            Nothing


languageFromPath : Maybe String -> Maybe String
languageFromPath maybePath =
    case maybePath of
        Just path ->
            case List.reverse (String.split "." path) of
                extension :: _ ->
                    if extension == path || String.isEmpty extension then
                        Nothing

                    else
                        Just (String.toLower extension)

                [] ->
                    Nothing

        Nothing ->
            Nothing


lineNumberGutter : Int -> String -> String
lineNumberGutter start content =
    content
        |> String.split "\n"
        |> List.indexedMap (\index _ -> String.fromInt (start + index))
        |> String.join "\n"


truncate : Int -> String -> String
truncate limit value =
    if String.length value > limit then
        String.left (limit - 3) value ++ "..."

    else
        value
