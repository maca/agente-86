module PiWebchat.Files exposing
    ( Model, Msg(..), Active, Status(..), Purpose(..), SharedFile, ReadyData, Preview(..), Error(..), Viewer(..)
    , init, active, clear, cancelAll, update
    , card, viewer, sharedFile, viewerKind, sanitizeName, errorText, formatSize, typeLabel
    )

{-| Shared-file cards, transfer state, and the in-page viewer.

# State

@docs Model, Msg, Active, Status, Purpose, SharedFile, ReadyData, Preview, Error, Viewer
@docs init, active, clear, cancelAll, update

# Views and policy

@docs card, viewer, sharedFile, viewerKind, sanitizeName, errorText, formatSize, typeLabel

-}

import Char
import Html exposing (Html, button, div, h2, h3, img, node, p, progress, section, span, text)
import Html.Attributes as Attr exposing (alt, attribute, class, classList, id, src, type_)
import Html.Events exposing (on, onClick)
import Html.Lazy exposing (lazy5)
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.Highlight as Highlight
import PiWebchat.Markdown as Markdown
import PiWebchat.Ports as Ports
import PiWebchat.Protocol exposing (Message(..), ToolState, ToolStatus(..))
import PiWebchat.Tool as Tool


{-| Only the selected session can have a live transfer. The shell owns its bytes.
-}
type alias Model =
    { nextRequest : Int
    , current : Maybe Active
    , pdfViewerEnabled : Bool
    }


{-| A transfer and the shared result that authorized it.
-}
type alias Active =
    { requestId : Int
    , sessionId : String
    , fileId : String
    , file : SharedFile
    , purpose : Purpose
    , status : Status
    }


{-| Why the bytes were requested.
-}
type Purpose
    = View
    | Download


{-| Transfer state shown on the originating card.
-}
type Status
    = Loading { received : Int, total : Int }
    | Ready ReadyData
    | Failed Error


{-| Metadata needed to draw a completed transfer. Text is capped by the shell.
-}
type alias ReadyData =
    { changed : Bool
    , size : Int
    , preview : Preview
    , note : Maybe String
    , markdownRendered : Bool
    , imageFullSize : Bool
    }


{-| A safe object URL, capped UTF-8 text, or an explanation instead of a preview.
-}
type Preview
    = NoPreview
    | ObjectUrl String
    | TextPreview { content : String, truncated : Bool }
    | Unavailable


{-| Failures with stable, user-facing guidance.
-}
type Error
    = Deleted
    | PiOffline
    | TooManyTransfers
    | TimedOut
    | Interrupted
    | Unauthorized
    | TooLarge
    | NotAFile
    | NotFound
    | ReadFailed


{-| Valid fields from `details.file`.
-}
type alias SharedFile =
    { path : String
    , name : String
    , title : Maybe String
    , mimeType : String
    , size : Int
    , sha256 : String
    }


{-| Viewer policy is selected by this module, never by a supplied Blob type.
-}
type Viewer
    = NoViewer
    | ImageViewer String
    | TextViewer
    | MarkdownViewer
    | PdfViewer
    | SourceViewer


{-| User actions and shell notifications.
-}
type Msg
    = Start String String SharedFile Purpose
    | Cancel
    | CloseViewer
    | DownloadViewer
    | ToggleMarkdown
    | ToggleImageSize
    | TransferProgress Int Int Int
    | TransferReady Int ReadyData
    | TransferFailed Int Error
    | DownloadStarted Int
    | PortEvent Decode.Value


{-| No request or retained file metadata.
-}
init : Bool -> Model
init pdfViewerEnabled =
    { nextRequest = 1, current = Nothing, pdfViewerEnabled = pdfViewerEnabled }


{-| The one active transfer, if any.
-}
active : Model -> Maybe Active
active =
    .current


{-| Forget the card state after a session or authentication boundary.
-}
clear : Model -> Model
clear model =
    { model | current = Nothing }


{-| Abort previews and ticket requests, releasing retained bytes and URLs.
-}
cancelAll : Cmd Msg
cancelAll =
    Ports.fileRequest (Encode.object [ ( "action", Encode.string "reset" ) ])


{-| Reduce card actions and port notifications. Stale request ids are ignored.
-}
update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        Start sessionId fileId file purpose ->
            let
                requestId =
                    model.nextRequest

                current =
                    { requestId = requestId
                    , sessionId = sessionId
                    , fileId = fileId
                    , file = file
                    , purpose = purpose
                    , status = Loading { received = 0, total = file.size }
                    }

                command =
                    case purpose of
                        View ->
                            Ports.fileRequest
                                (Encode.object
                                    [ ( "action", Encode.string "start" )
                                    , ( "requestId", Encode.int requestId )
                                    , ( "sessionId", Encode.string sessionId )
                                    , ( "fileId", Encode.string fileId )
                                    , ( "viewer", Encode.string (viewerName (viewerKind model.pdfViewerEnabled file)) )
                                    , ( "blobType", Encode.string (viewerBlobType (viewerKind model.pdfViewerEnabled file)) )
                                    ]
                                )

                        Download ->
                            nativeDownloadCommand requestId sessionId fileId
            in
            ( { model | nextRequest = requestId + 1, current = Just current }
            , command
            )

        Cancel ->
            ( clear model, cancelCurrent model )

        CloseViewer ->
            ( clear model, cancelCurrent model )

        DownloadViewer ->
            case model.current of
                Just current ->
                    case ( current.purpose, current.status ) of
                        ( View, Ready _ ) ->
                            ( { model | nextRequest = model.nextRequest + 1 }
                            , nativeDownloadCommand model.nextRequest current.sessionId current.fileId
                            )

                        _ ->
                            ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        ToggleMarkdown ->
            ( mapReady (\ready -> { ready | markdownRendered = not ready.markdownRendered }) model, Cmd.none )

        ToggleImageSize ->
            ( mapReady (\ready -> { ready | imageFullSize = not ready.imageFullSize }) model, Cmd.none )

        TransferProgress requestId received total ->
            case currentFor requestId model of
                Just current ->
                    case current.status of
                        Loading _ ->
                            ( { model | current = Just { current | status = Loading { received = received, total = total } } }, Cmd.none )

                        _ ->
                            ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        TransferReady requestId ready ->
            case currentFor requestId model of
                Just current ->
                    ( { model | current = Just { current | status = Ready ready } }, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        TransferFailed requestId error ->
            case currentFor requestId model of
                Just current ->
                    ( { model | current = Just { current | status = Failed error } }, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        DownloadStarted requestId ->
            case currentFor requestId model of
                Just current ->
                    if current.purpose == Download then
                        ( clear model, Cmd.none )

                    else
                        ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        PortEvent value ->
            case Decode.decodeValue eventDecoder value of
                Ok event ->
                    update event model

                Err _ ->
                    ( model, Cmd.none )



mapReady : (ReadyData -> ReadyData) -> Model -> Model
mapReady change model =
    case model.current of
        Just current ->
            case current.status of
                Ready ready ->
                    { model | current = Just { current | status = Ready (change ready) } }

                _ ->
                    model

        Nothing ->
            model


currentFor : Int -> Model -> Maybe Active
currentFor requestId model =
    model.current
        |> Maybe.andThen
            (\current ->
                if current.requestId == requestId then
                    Just current

                else
                    Nothing
            )


cancelCurrent : Model -> Cmd Msg
cancelCurrent model =
    case model.current of
        Just current ->
            Ports.fileRequest
                (Encode.object
                    [ ( "action", Encode.string "cancel" )
                    , ( "requestId", Encode.int current.requestId )
                    ]
                )

        Nothing ->
            Cmd.none


nativeDownloadCommand : Int -> String -> String -> Cmd Msg
nativeDownloadCommand requestId sessionId fileId =
    Ports.fileRequest
        (Encode.object
            [ ( "action", Encode.string "download" )
            , ( "requestId", Encode.int requestId )
            , ( "sessionId", Encode.string sessionId )
            , ( "fileId", Encode.string fileId )
            ]
        )


viewerName : Viewer -> String
viewerName kind =
    case kind of
        NoViewer ->
            "none"

        ImageViewer _ ->
            "image"

        TextViewer ->
            "text"

        MarkdownViewer ->
            "markdown"

        PdfViewer ->
            "pdf"

        SourceViewer ->
            "source"


viewerBlobType : Viewer -> String
viewerBlobType kind =
    case kind of
        ImageViewer mimeType ->
            mimeType

        PdfViewer ->
            "application/pdf"

        _ ->
            ""


eventDecoder : Decode.Decoder Msg
eventDecoder =
    Decode.field "status" Decode.string
        |> Decode.andThen
            (\status ->
                case status of
                    "progress" ->
                        Decode.map3 TransferProgress
                            (Decode.field "requestId" Decode.int)
                            (Decode.field "received" Decode.int)
                            (Decode.field "total" Decode.int)

                    "ready" ->
                        Decode.map2 TransferReady
                            (Decode.field "requestId" Decode.int)
                            readyDecoder

                    "error" ->
                        Decode.map2 TransferFailed
                            (Decode.field "requestId" Decode.int)
                            (Decode.field "error" (Decode.string |> Decode.map errorFromCode))

                    "downloaded" ->
                        Decode.map DownloadStarted (Decode.field "requestId" Decode.int)

                    _ ->
                        Decode.fail "unknown file event"
            )


readyDecoder : Decode.Decoder ReadyData
readyDecoder =
    Decode.map6 ReadyData
        (Decode.field "changed" Decode.bool)
        (Decode.field "size" Decode.int)
        previewDecoder
        (Decode.maybe (Decode.field "note" Decode.string))
        (Decode.succeed True)
        (Decode.succeed False)


previewDecoder : Decode.Decoder Preview
previewDecoder =
    Decode.field "preview" Decode.string
        |> Decode.andThen
            (\kind ->
                case kind of
                    "none" ->
                        Decode.succeed NoPreview

                    "object" ->
                        Decode.map ObjectUrl (Decode.field "url" Decode.string)

                    "text" ->
                        Decode.map2 (\content truncated -> TextPreview { content = content, truncated = truncated })
                            (Decode.field "text" Decode.string)
                            (Decode.field "truncated" Decode.bool)

                    "unavailable" ->
                        Decode.succeed Unavailable

                    _ ->
                        Decode.fail "unknown preview"
            )


errorFromCode : String -> Error
errorFromCode code =
    case code of
        "deleted" ->
            Deleted

        "offline" ->
            PiOffline

        "busy" ->
            TooManyTransfers

        "timeout" ->
            TimedOut

        "interrupted" ->
            Interrupted

        "unauthorized" ->
            Unauthorized

        "too-large" ->
            TooLarge

        "not-a-file" ->
            NotAFile

        "not-found" ->
            NotFound

        _ ->
            ReadFailed


{-| Decode a file only from a successful, completed `share_file` result.
-}
sharedFile : ToolState -> Maybe Message -> Maybe SharedFile
sharedFile state resultMessage =
    case resultMessage of
        Just (ToolResultMessage result) ->
            if
                state.status
                    == ToolDone
                    && state.toolName
                    == "share_file"
                    && result.toolName
                    == "share_file"
                    && result.toolCallId
                    == state.toolCallId
                    && not result.isError
            then
                decodeDetails result.details

            else
                Nothing

        _ ->
            Nothing


decodeDetails : Maybe Decode.Value -> Maybe SharedFile
decodeDetails details =
    details
        |> Maybe.andThen (\value -> Result.toMaybe (Decode.decodeValue (Decode.field "file" fileDecoder) value))


fileDecoder : Decode.Decoder SharedFile
fileDecoder =
    Decode.map6 SharedFile
        (Decode.field "path" Decode.string)
        (Decode.field "name" Decode.string)
        optionalTitle
        (Decode.field "mimeType" Decode.string)
        (Decode.field "size" Decode.int)
        (Decode.field "sha256" Decode.string)
        |> Decode.andThen validateFile


optionalTitle : Decode.Decoder (Maybe String)
optionalTitle =
    Decode.value
        |> Decode.andThen
            (\value ->
                case Decode.decodeValue (Decode.field "title" Decode.value) value of
                    Ok _ ->
                        Decode.field "title" (Decode.nullable Decode.string)

                    Err _ ->
                        Decode.succeed Nothing
            )


validateFile : SharedFile -> Decode.Decoder SharedFile
validateFile file =
    if
        String.startsWith "/" file.path
            && String.length file.path
            <= 4096
            && not (String.isEmpty file.name)
            && String.length file.name
            <= 1024
            && Maybe.withDefault True (Maybe.map (\title -> String.length title <= 1024) file.title)
            && not (String.isEmpty file.mimeType)
            && String.length file.mimeType
            <= 255
            && file.size
            >= 0
            && file.size
            <= 52428800
            && String.length file.sha256
            == 64
            && String.all
                (\character ->
                    let
                        code =
                            Char.toCode character
                    in
                    (code >= Char.toCode '0' && code <= Char.toCode '9') || (code >= Char.toCode 'a' && code <= Char.toCode 'f')
                )
                file.sha256
    then
        Decode.succeed file

    else
        Decode.fail "invalid shared file details"


{-| Remove path separators and ASCII/C1 controls from a download name.
-}
sanitizeName : String -> String
sanitizeName name =
    let
        cleaned =
            name
                |> String.filter
                    (\character ->
                        let
                            code =
                                Char.toCode character
                        in
                        character /= '/' && character /= '\\' && code > 31 && (code < 127 || code > 159)
                    )

        final =
            if String.isEmpty (String.trim cleaned) || cleaned == "." || cleaned == ".." then
                "download"

            else
                cleaned
    in
    final


{-| The fixed viewer allow-list. A known extension wins over a hostile MIME.
PDF is offered only when the browser reports an inline viewer at startup.
-}
viewerKind : Bool -> SharedFile -> Viewer
viewerKind pdfViewerEnabled file =
    case extension file.name of
        "png" ->
            ImageViewer "image/png"

        "jpg" ->
            ImageViewer "image/jpeg"

        "jpeg" ->
            ImageViewer "image/jpeg"

        "gif" ->
            ImageViewer "image/gif"

        "webp" ->
            ImageViewer "image/webp"

        "avif" ->
            ImageViewer "image/avif"

        "bmp" ->
            ImageViewer "image/bmp"

        "md" ->
            MarkdownViewer

        "markdown" ->
            MarkdownViewer

        "pdf" ->
            if pdfViewerEnabled then
                PdfViewer

            else
                NoViewer

        "html" ->
            SourceViewer

        "htm" ->
            SourceViewer

        "svg" ->
            SourceViewer

        "xml" ->
            SourceViewer

        ext ->
            if List.member ext textExtensions then
                TextViewer

            else
                viewerFromMime pdfViewerEnabled (String.toLower file.mimeType)


viewerFromMime : Bool -> String -> Viewer
viewerFromMime pdfViewerEnabled mimeType =
    case mimeType of
        "image/png" ->
            ImageViewer "image/png"

        "image/jpeg" ->
            ImageViewer "image/jpeg"

        "image/gif" ->
            ImageViewer "image/gif"

        "image/webp" ->
            ImageViewer "image/webp"

        "image/avif" ->
            ImageViewer "image/avif"

        "image/bmp" ->
            ImageViewer "image/bmp"

        "text/markdown" ->
            MarkdownViewer

        "application/pdf" ->
            if pdfViewerEnabled then
                PdfViewer

            else
                NoViewer

        "text/html" ->
            SourceViewer

        "image/svg+xml" ->
            SourceViewer

        "application/xml" ->
            SourceViewer

        "text/xml" ->
            SourceViewer

        "application/json" ->
            TextViewer

        "text/csv" ->
            TextViewer

        "text/plain" ->
            TextViewer

        _ ->
            if String.startsWith "text/" mimeType && mimeType /= "text/html" && mimeType /= "text/xml" then
                TextViewer

            else
                NoViewer


textExtensions : List String
textExtensions =
    [ "bash", "c", "cc", "cjs", "conf", "cpp", "cs", "css", "csv", "elm", "fish", "go", "h", "hpp", "java", "js", "json", "jsonl", "jsx", "log", "mjs", "nix", "py", "rb", "rs", "scss", "sh", "text", "toml", "ts", "tsv", "tsx", "txt", "yaml", "yml", "zsh" ]


extension : String -> String
extension name =
    name
        |> String.split "."
        |> List.reverse
        |> List.head
        |> Maybe.map String.toLower
        |> Maybe.withDefault ""


{-| A readable type label independent of viewer availability.
-}
typeLabel : SharedFile -> String
typeLabel file =
    case viewerKind True file of
        ImageViewer "image/png" ->
            "PNG image"

        ImageViewer "image/jpeg" ->
            "JPEG image"

        ImageViewer "image/gif" ->
            "GIF image"

        ImageViewer "image/webp" ->
            "WebP image"

        ImageViewer "image/avif" ->
            "AVIF image"

        ImageViewer "image/bmp" ->
            "BMP image"

        ImageViewer _ ->
            "Image"

        MarkdownViewer ->
            "Markdown document"

        PdfViewer ->
            "PDF document"

        SourceViewer ->
            String.toUpper (extension file.name) ++ " source"

        TextViewer ->
            case extension file.name of
                "json" ->
                    "JSON"

                "csv" ->
                    "CSV"

                "txt" ->
                    "Plain text"

                "log" ->
                    "Log file"

                _ ->
                    "Text / source code"

        NoViewer ->
            if String.isEmpty file.mimeType then
                "File"

            else
                "File (" ++ file.mimeType ++ ")"


{-| Binary size with at most one decimal place.
-}
formatSize : Int -> String
formatSize bytes =
    if bytes < 1024 then
        String.fromInt bytes ++ " B"

    else if bytes < 1048576 then
        decimal (toFloat bytes / 1024) ++ " KB"

    else
        decimal (toFloat bytes / 1048576) ++ " MB"


decimal : Float -> String
decimal value =
    let
        scaled =
            round (value * 10)
    in
    if remainderBy 10 scaled == 0 then
        String.fromInt (scaled // 10)

    else
        String.fromInt (scaled // 10) ++ "." ++ String.fromInt (remainderBy 10 scaled)


{-| Plain guidance for every transfer failure.
-}
errorText : Error -> String
errorText error =
    case error of
        Deleted ->
            "This file was deleted after it was shared. Ask the agent to share the current file again."

        PiOffline ->
            "Pi is not running for this session. Reconnect or restart the session, then try again."

        TooManyTransfers ->
            "Too many file transfers are running. Cancel one or wait for one to finish, then try again."

        TimedOut ->
            "The file transfer timed out. Check that pi is responsive, then try again."

        Interrupted ->
            "The transfer was interrupted before the complete file arrived. Try again; nothing was saved."

        Unauthorized ->
            "Your sign-in expired. Sign in again, then try the file again."

        TooLarge ->
            "The file is larger than the 50 MB sharing limit. Ask the agent for a smaller file."

        NotAFile ->
            "The shared path is no longer a regular file. Ask the agent to share a file instead."

        NotFound ->
            "This share is not available in the current session branch. Ask the agent to share it again."

        ReadFailed ->
            "Pi could not read this file. Try again, or ask the agent to share it again if the problem continues."


{-| Render a file card when valid, otherwise the ordinary collapsed tool card.
-}
card : String -> Bool -> ToolState -> Maybe Message -> Maybe Decode.Value -> Model -> Html Msg
card sessionId toolsExpanded state resultMessage arguments model =
    case sharedFile state resultMessage of
        Nothing ->
            Tool.cardWithArgs toolsExpanded state resultMessage arguments

        Just _ ->
            lazy5 decodedCard sessionId state.toolCallId resultMessage (activeFor sessionId state.toolCallId model) model.pdfViewerEnabled


activeFor : String -> String -> Model -> Maybe Active
activeFor sessionId fileId model =
    model.current
        |> Maybe.andThen
            (\current ->
                if current.sessionId == sessionId && current.fileId == fileId then
                    Just current

                else
                    Nothing
            )


decodedCard : String -> String -> Maybe Message -> Maybe Active -> Bool -> Html Msg
decodedCard sessionId fileId resultMessage current pdfViewerEnabled =
    case resultMessage of
        Just (ToolResultMessage result) ->
            case decodeDetails result.details of
                Just file ->
                    fileCard pdfViewerEnabled sessionId fileId file current

                Nothing ->
                    text ""

        _ ->
            text ""


fileCard : Bool -> String -> String -> SharedFile -> Maybe Active -> Html Msg
fileCard pdfViewerEnabled sessionId fileId file current =
    div [ class "file-card", attribute "data-file-id" fileId ]
        [ div [ class "file-card-heading" ]
            [ h3 [ class "file-card-title" ] [ text (displayTitle file) ]
            , if hasDistinctTitle file then
                div [ class "file-card-name" ] [ text file.name ]

              else
                text ""
            ]
        , div [ class "file-card-meta" ]
            [ span [] [ text (typeLabel file) ]
            , span [] [ text (formatSize file.size) ]
            ]
        , case current of
            Nothing ->
                initialActions pdfViewerEnabled sessionId fileId file

            Just currentActive ->
                activeCard currentActive
        ]


displayTitle : SharedFile -> String
displayTitle file =
    case file.title of
        Just title ->
            if String.isEmpty (String.trim title) then
                file.name

            else
                title

        Nothing ->
            file.name


hasDistinctTitle : SharedFile -> Bool
hasDistinctTitle file =
    Maybe.map (\title -> not (String.isEmpty (String.trim title)) && title /= file.name) file.title
        |> Maybe.withDefault False


initialActions : Bool -> String -> String -> SharedFile -> Html Msg
initialActions pdfViewerEnabled sessionId fileId file =
    div [ class "file-card-actions" ]
        [ actionButton
            sessionId
            fileId
            file
            (if viewerKind pdfViewerEnabled file /= NoViewer then
                View

             else
                Download
            )
        ]


actionButton : String -> String -> SharedFile -> Purpose -> Html Msg
actionButton sessionId fileId file purpose =
    case purpose of
        View ->
            button
                [ class "button file-view", type_ "button", onClick (Start sessionId fileId file View) ]
                [ text "View" ]

        Download ->
            button
                [ class "button primary file-download", type_ "button", onClick (Start sessionId fileId file Download) ]
                [ text "Download" ]


activeCard : Active -> Html Msg
activeCard current =
    case current.status of
        Loading progressData ->
            case current.purpose of
                View ->
                    div [ class "file-transfer" ]
                        [ div [ class "file-progress-label" ]
                            [ text
                                ("Receiving "
                                    ++ current.file.name
                                    ++ ": "
                                    ++ formatSize progressData.received
                                    ++ " of "
                                    ++ formatSize progressData.total
                                )
                            ]
                        , progress
                            [ Attr.max (String.fromInt (max 1 progressData.total))
                            , Attr.value (String.fromInt progressData.received)
                            , attribute "aria-label" ("Received " ++ String.fromInt progressData.received ++ " of " ++ String.fromInt progressData.total ++ " bytes")
                            ]
                            []
                        , button [ class "button file-cancel", type_ "button", onClick Cancel ] [ text "Cancel" ]
                        ]

                Download ->
                    div [ class "file-transfer" ]
                        [ p [ class "file-download-pending", attribute "role" "status" ] [ text "Starting download…" ] ]

        Failed error ->
            div [ class "file-transfer" ]
                [ p [ class "file-error", attribute "role" "alert" ] [ text ("Error: " ++ errorText error) ]
                , div [ class "file-card-actions" ] [ actionButton current.sessionId current.fileId current.file current.purpose ]
                ]

        Ready ready ->
            div [ class "file-transfer" ]
                [ changedNotice ready.changed
                , p [ class "file-ready" ] [ text "Viewer open. Closing it releases the file from this page." ]
                , button [ class "button file-close", type_ "button", onClick CloseViewer ] [ text "Close viewer" ]
                ]


changedNotice : Bool -> Html Msg
changedNotice changed =
    if changed then
        p [ class "file-changed" ] [ text "Changed since shared: the bytes received are the file's current contents." ]

    else
        text ""


{-| Full-screen dialog for a ready View transfer.
-}
viewer : Model -> Html Msg
viewer model =
    case model.current of
        Just current ->
            case ( current.purpose, current.status ) of
                ( View, Ready ready ) ->
                    viewerDialog model.pdfViewerEnabled current ready

                _ ->
                    text ""

        Nothing ->
            text ""


viewerDialog : Bool -> Active -> ReadyData -> Html Msg
viewerDialog pdfViewerEnabled current ready =
    div [ class "file-viewer-overlay" ]
        [ section
            [ class "file-viewer-dialog"
            , id "file-viewer-dialog"
            , attribute "role" "dialog"
            , attribute "aria-modal" "true"
            , attribute "aria-labelledby" "file-viewer-title"
            , Attr.tabindex -1
            , on "keydown" escapeDecoder
            ]
            [ div [ class "file-viewer-header" ]
                [ div [ class "file-viewer-heading" ]
                    [ h2 [ id "file-viewer-title", class "file-viewer-title" ] [ text (displayTitle current.file) ]
                    , if hasDistinctTitle current.file then
                        div [ class "file-viewer-name" ] [ text current.file.name ]

                      else
                        text ""
                    ]
                , div [ class "file-viewer-actions" ]
                    [ button [ class "button primary file-viewer-download", type_ "button", onClick DownloadViewer ] [ text "Download" ]
                    , button [ class "button file-viewer-close", id "file-viewer-close", type_ "button", onClick CloseViewer ] [ text "Close" ]
                    ]
                ]
            , changedNotice ready.changed
            , div [ class "file-viewer-content" ] [ previewContent pdfViewerEnabled current ready ]
            ]
        ]


escapeDecoder : Decode.Decoder Msg
escapeDecoder =
    Decode.field "key" Decode.string
        |> Decode.andThen
            (\key ->
                if key == "Escape" then
                    Decode.succeed CloseViewer

                else
                    Decode.fail "not escape"
            )


previewContent : Bool -> Active -> ReadyData -> Html Msg
previewContent pdfViewerEnabled current ready =
    case ( viewerKind pdfViewerEnabled current.file, ready.preview ) of
        ( ImageViewer _, ObjectUrl url ) ->
            div [ class "file-image-viewer" ]
                [ button [ class "button file-image-size", type_ "button", onClick ToggleImageSize ]
                    [ text
                        (if ready.imageFullSize then
                            "Fit to screen"

                         else
                            "Full size"
                        )
                    ]
                , div [ classList [ ( "file-image-scroll", True ), ( "full-size", ready.imageFullSize ) ] ]
                    [ img
                        [ src url
                        , alt (displayTitle current.file)
                        , classList [ ( "file-image", True ), ( "full-size", ready.imageFullSize ) ]
                        ]
                        []
                    ]
                ]

        ( PdfViewer, ObjectUrl url ) ->
            node "object"
                [ class "file-pdf"
                , attribute "data" url
                , type_ "application/pdf"
                , attribute "aria-label" (displayTitle current.file)
                ]
                [ p [] [ text "This browser could not display the PDF. Use Download to save it." ] ]

        ( MarkdownViewer, TextPreview contents ) ->
            div [ class "file-markdown-viewer" ]
                [ div [ class "file-view-mode", attribute "aria-label" "Markdown view" ]
                    [ button
                        [ class "button file-markdown-rendered"
                        , type_ "button"
                        , onClick ToggleMarkdown
                        , attribute "aria-pressed" (boolString ready.markdownRendered)
                        ]
                        [ text "Rendered" ]
                    , button
                        [ class "button file-markdown-source"
                        , type_ "button"
                        , onClick ToggleMarkdown
                        , attribute "aria-pressed" (boolString (not ready.markdownRendered))
                        ]
                        [ text "Source" ]
                    ]
                , truncationNotice contents.truncated
                , if ready.markdownRendered then
                    div [ class "file-markdown" ] [ Markdown.toSharedHtml contents.content ]

                  else
                    sourceBlock current.file contents.content
                ]

        ( _, TextPreview contents ) ->
            div [ class "file-text-viewer" ]
                [ truncationNotice contents.truncated
                , sourceBlock current.file contents.content
                ]

        ( _, Unavailable ) ->
            div [ class "file-unavailable" ]
                [ p [] [ text (Maybe.withDefault "This file cannot be shown safely here. Use Download to save it." ready.note) ] ]

        _ ->
            div [ class "file-unavailable" ]
                [ p [] [ text "This file cannot be shown here. Use Download to save it." ] ]


truncationNotice : Bool -> Html Msg
truncationNotice truncated =
    if truncated then
        p [ class "file-truncated" ] [ text "Preview capped at 1 MiB of text. Download the file to read the rest." ]

    else
        text ""


sourceBlock : SharedFile -> String -> Html Msg
sourceBlock file content =
    div [ class "file-viewer-code" ] [ Highlight.block (extension file.name) content ]


boolString : Bool -> String
boolString value =
    if value then
        "true"

    else
        "false"
