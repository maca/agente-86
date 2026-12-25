module FilesTest exposing (suite)

import Expect
import Html.Attributes as Attr
import Json.Decode as Decode
import Json.Encode as Encode
import PiWebchat.App as App
import PiWebchat.Auth as Auth
import PiWebchat.Files as Files
import PiWebchat.Protocol as Protocol
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Shared files"
        [ describe "details decoding" decodingTests
        , describe "viewer policy" policyTests
        , describe "card rendering" cardTests
        , describe "transfer state" stateTests
        , describe "application lifecycle" applicationTests
        ]


decodingTests : List Test
decodingTests =
    [ test "decodes a complete successful result" <| \_ ->
        Files.sharedFile doneState (Just (result False validDetails))
            |> Expect.equal (Just shared)
    , test "decodes details without an optional title" <| \_ ->
        let
            withoutTitle =
                Encode.object
                    [ ( "file"
                      , Encode.object
                            [ ( "path", Encode.string "/tmp/picture.png" )
                            , ( "name", Encode.string "picture.png" )
                            , ( "mimeType", Encode.string "image/png" )
                            , ( "size", Encode.int 1234 )
                            , ( "sha256", Encode.string sha )
                            ]
                      )
                    ]
        in
        Files.sharedFile doneState (Just (result False withoutTitle))
            |> Maybe.andThen .title
            |> Expect.equal Nothing
    , test "rejects partial and hostile fields instead of partially decoding them" <| \_ ->
        let
            hostile =
                [ Encode.object []
                , Encode.object [ ( "file", Encode.string "not an object" ) ]
                , withFileField "path" (Encode.string "relative.png")
                , withFileField "name" Encode.null
                , withFileField "name" (Encode.string "")
                , withFileField "title" (Encode.int 7)
                , withFileField "mimeType" (Encode.string "")
                , withFileField "size" (Encode.int -1)
                , withFileField "size" (Encode.int 52428801)
                , withFileField "sha256" (Encode.string (String.repeat 64 "G"))
                , withFileField "sha256" (Encode.string (String.repeat 64 "１"))
                , withFileField "sha256" (Encode.string "abcd")
                ]
        in
        hostile
            |> List.map (\details -> Files.sharedFile doneState (Just (result False details)))
            |> Expect.equal (List.repeat (List.length hostile) Nothing)
    , test "requires the matching successful share_file result and completed state" <| \_ ->
        let
            wrongName =
                { doneState | toolName = "read" }

            wrongId =
                case result False validDetails of
                    Protocol.ToolResultMessage value ->
                        Protocol.ToolResultMessage { value | toolCallId = "other" }

                    other ->
                        other
        in
        [ Files.sharedFile { doneState | status = Protocol.ToolRunning } (Just (result False validDetails))
        , Files.sharedFile { doneState | status = Protocol.ToolError } (Just (result False validDetails))
        , Files.sharedFile doneState (Just (result True validDetails))
        , Files.sharedFile wrongName (Just (result False validDetails))
        , Files.sharedFile doneState (Just wrongId)
        , Files.sharedFile doneState Nothing
        ]
            |> Expect.equal (List.repeat 6 Nothing)
    ]


policyTests : List Test
policyTests =
    [ test "allows only owned image Blob types" <| \_ ->
        [ ( "a.png", "text/html" )
        , ( "a.jpg", "application/octet-stream" )
        , ( "a.jpeg", "application/octet-stream" )
        , ( "a.gif", "application/octet-stream" )
        , ( "a.webp", "application/octet-stream" )
        , ( "a.avif", "application/octet-stream" )
        , ( "a.bmp", "application/octet-stream" )
        ]
            |> List.map (\( name, mimeType ) -> Files.viewerKind True (fileNamed name mimeType))
            |> Expect.equal
                [ Files.ImageViewer "image/png"
                , Files.ImageViewer "image/jpeg"
                , Files.ImageViewer "image/jpeg"
                , Files.ImageViewer "image/gif"
                , Files.ImageViewer "image/webp"
                , Files.ImageViewer "image/avif"
                , Files.ImageViewer "image/bmp"
                ]
    , test "selects text Markdown PDF and source-only viewers" <| \_ ->
        [ ( "notes.txt", "application/octet-stream" )
        , ( "data.json", "application/octet-stream" )
        , ( "data.csv", "application/octet-stream" )
        , ( "run.log", "application/octet-stream" )
        , ( "README.md", "application/octet-stream" )
        , ( "paper.pdf", "application/octet-stream" )
        , ( "attack.html", "image/png" )
        , ( "attack.svg", "image/png" )
        , ( "attack.xml", "image/png" )
        ]
            |> List.map (\( name, mimeType ) -> Files.viewerKind True (fileNamed name mimeType))
            |> Expect.equal
                [ Files.TextViewer
                , Files.TextViewer
                , Files.TextViewer
                , Files.TextViewer
                , Files.MarkdownViewer
                , Files.PdfViewer
                , Files.SourceViewer
                , Files.SourceViewer
                , Files.SourceViewer
                ]
    , test "uses a safe MIME allow-list when the extension is unknown" <| \_ ->
        [ Files.viewerKind True (fileNamed "no-extension" "text/plain")
        , Files.viewerKind True (fileNamed "no-extension" "application/json")
        , Files.viewerKind True (fileNamed "no-extension" "text/html")
        , Files.viewerKind True (fileNamed "movie.mp4" "video/mp4")
        , Files.viewerKind True (fileNamed "archive.zip" "application/zip")
        , Files.viewerKind True (fileNamed "sound.mp3" "audio/mpeg")
        ]
            |> Expect.equal
                [ Files.TextViewer, Files.TextViewer, Files.SourceViewer, Files.NoViewer, Files.NoViewer, Files.NoViewer ]
    , test "offers PDF only when the browser reports inline support" <| \_ ->
        let
            byExtension =
                fileNamed "paper.pdf" "application/octet-stream"

            byMime =
                fileNamed "document" "application/pdf"
        in
        Expect.all
            [ \_ -> Files.viewerKind True byExtension |> Expect.equal Files.PdfViewer
            , \_ -> Files.viewerKind True byMime |> Expect.equal Files.PdfViewer
            , \_ -> Files.viewerKind False byExtension |> Expect.equal Files.NoViewer
            , \_ -> Files.viewerKind False byMime |> Expect.equal Files.NoViewer
            , \_ -> Files.typeLabel byExtension |> Expect.equal "PDF document"
            ]
            ()
    ]


cardTests : List Test
cardTests =
    [ test "shows metadata and exactly one View action for a viewable file" <| \_ ->
        Files.card "child" False doneState (Just (result False validDetails)) Nothing (Files.init True)
            |> Query.fromHtml
            |> Expect.all
                [ Query.has [ Selector.class "file-card", Selector.text "Quarterly report" ]
                , Query.has [ Selector.class "file-card-name", Selector.text "picture.png" ]
                , Query.has [ Selector.text "PNG image", Selector.text "1.2 KB" ]
                , Query.findAll [ Selector.tag "button" ] >> Query.count (Expect.equal 1)
                , Query.find [ Selector.class "file-view" ] >> Query.has [ Selector.tag "button", Selector.text "View" ]
                , Query.hasNot [ Selector.class "file-download", Selector.tag "details" ]
                ]
    , test "does not offer View for an unknown type" <| \_ ->
        let
            binary =
                fileNamed "firmware.bin" "application/octet-stream"

            details =
                detailsFor binary
        in
        Files.card "child" False doneState (Just (result False details)) Nothing (Files.init True)
            |> Query.fromHtml
            |> Expect.all
                [ Query.findAll [ Selector.tag "button" ] >> Query.count (Expect.equal 1)
                , Query.has [ Selector.class "file-download", Selector.text "Download" ]
                , Query.hasNot [ Selector.class "file-view" ]
                ]
    , test "PDF cards follow browser support and retain one action" <| \_ ->
        let
            pdf =
                detailsFor (fileNamed "paper.pdf" "application/pdf")

            check supported present absent =
                Files.card "child" False doneState (Just (result False pdf)) Nothing (Files.init supported)
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.findAll [ Selector.tag "button" ] >> Query.count (Expect.equal 1)
                        , Query.has [ Selector.class present ]
                        , Query.hasNot [ Selector.class absent ]
                        ]
        in
        Expect.all
            [ \_ -> check True "file-view" "file-download"
            , \_ -> check False "file-download" "file-view"
            ]
            ()
    , test "falls back to ordinary cards for running failed and invalid results" <| \_ ->
        [ Files.card "child" False { doneState | status = Protocol.ToolRunning } (Just (result False validDetails)) Nothing (Files.init True)
        , Files.card "child" False doneState (Just (result True validDetails)) Nothing (Files.init True)
        , Files.card "child" False doneState (Just (result False (Encode.object []))) Nothing (Files.init True)
        ]
            |> List.map Query.fromHtml
            |> List.map (Query.has [ Selector.class "tool-card" ])
            |> List.map (\assertion () -> assertion)
            |> Expect.all
            |> (\check -> check ())
    , test "sanitises separators controls empty names and dot paths" <| \_ ->
        [ Files.sanitizeName "../../etc/passwd"
        , Files.sanitizeName "..\\..\\evil.exe"
        , Files.sanitizeName "bad\u{0000}\u{0001}\u{007f}\u{0080}name.txt"
        , Files.sanitizeName "/\\\u{0000}"
        , Files.sanitizeName ".."
        , Files.sanitizeName "a very long but valid name.md"
        ]
            |> Expect.equal
                [ "....etcpasswd", "....evil.exe", "badname.txt", "download", "download", "a very long but valid name.md" ]
    , test "formats byte sizes for readers" <| \_ ->
        [ Files.formatSize 0, Files.formatSize 1023, Files.formatSize 1024, Files.formatSize 1536, Files.formatSize 1048576, Files.formatSize 5242880 ]
            |> Expect.equal [ "0 B", "1023 B", "1 KB", "1.5 KB", "1 MB", "5 MB" ]
    , test "gives every failure a reason and next action" <| \_ ->
        [ Files.Deleted, Files.PiOffline, Files.TooManyTransfers, Files.TimedOut, Files.Interrupted, Files.Unauthorized, Files.TooLarge, Files.NotAFile, Files.NotFound, Files.ReadFailed ]
            |> List.map Files.errorText
            |> Expect.equal
                [ "This file was deleted after it was shared. Ask the agent to share the current file again."
                , "Pi is not running for this session. Reconnect or restart the session, then try again."
                , "Too many file transfers are running. Cancel one or wait for one to finish, then try again."
                , "The file transfer timed out. Check that pi is responsive, then try again."
                , "The transfer was interrupted before the complete file arrived. Try again; nothing was saved."
                , "Your sign-in expired. Sign in again, then try the file again."
                , "The file is larger than the 50 MB sharing limit. Ask the agent for a smaller file."
                , "The shared path is no longer a regular file. Ask the agent to share a file instead."
                , "This share is not available in the current session branch. Ask the agent to share it again."
                , "Pi could not read this file. Try again, or ask the agent to share it again if the problem continues."
                ]
    ]


stateTests : List Test
stateTests =
    [ test "start records the owning nested session and purpose" <| \_ ->
        Files.active started
            |> Expect.equal
                (Just
                    { requestId = 1
                    , sessionId = "child"
                    , fileId = "call-1"
                    , file = shared
                    , purpose = Files.View
                    , status = Files.Loading { received = 0, total = shared.size }
                    }
                )
    , test "progress and ready update only the matching request" <| \_ ->
        let
            ( progressed, _ ) =
                Files.update (Files.TransferProgress 1 100 1234) started

            ( stale, _ ) =
                Files.update (Files.TransferProgress 99 999 1234) progressed

            ( completed, _ ) =
                Files.update (Files.TransferReady 1 ready) stale
        in
        Expect.all
            [ \_ -> Files.active progressed |> Maybe.map .status |> Expect.equal (Just (Files.Loading { received = 100, total = 1234 }))
            , \_ -> Expect.equal (Files.active progressed) (Files.active stale)
            , \_ -> Files.active completed |> Maybe.map .status |> Expect.equal (Just (Files.Ready ready))
            ]
            ()
    , test "cancel clears the active card and its bytes owner" <| \_ ->
        Tuple.first (Files.update Files.Cancel started)
            |> Files.active
            |> Expect.equal Nothing
    , test "errors stay on their originating card" <| \_ ->
        let
            ( failed, _ ) =
                Files.update (Files.TransferFailed 1 Files.Deleted) started
        in
        Files.card "child" False doneState (Just (result False validDetails)) Nothing failed
            |> Query.fromHtml
            |> Expect.all
                [ Query.find [ Selector.class "file-error" ]
                    >> Query.has [ Selector.text "deleted", Selector.text "share the current file again" ]
                , Query.findAll [ Selector.tag "button" ] >> Query.count (Expect.equal 1)
                , Query.has [ Selector.class "file-view" ]
                , Query.hasNot [ Selector.class "file-download" ]
                ]
    , test "native download has no byte progress or second action" <| \_ ->
        let
            ( downloading, _ ) =
                Files.update (Files.Start "child" "call-1" shared Files.Download) (Files.init True)

            ( startedDownload, _ ) =
                Files.update (Files.DownloadStarted 1) downloading
        in
        Expect.all
            [ \_ ->
                Files.card "child" False doneState (Just (result False validDetails)) Nothing downloading
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.class "file-download-pending", Selector.text "Starting download" ]
                        , Query.hasNot [ Selector.tag "progress", Selector.class "file-save", Selector.text "Discard" ]
                        ]
            , \_ -> Files.active startedDownload |> Expect.equal Nothing
            ]
            ()
    , test "closing the viewer clears it and Escape emits CloseViewer" <| \_ ->
        let
            ( completed, _ ) =
                Files.update (Files.TransferReady 1 ready) started

            overlay =
                Files.viewer completed
        in
        Expect.all
            [ \_ ->
                overlay
                    |> Query.fromHtml
                    |> Query.find [ Selector.attribute (Attr.attribute "role" "dialog") ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-modal" "true") ]
            , \_ ->
                overlay
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "file-image" ]
                    |> Query.has [ Selector.attribute (Attr.src "blob:safe-image") ]
            , \_ ->
                overlay
                    |> Query.fromHtml
                    |> Query.find [ Selector.id "file-viewer-dialog" ]
                    |> Event.simulate (Event.custom "keydown" (Encode.object [ ( "key", Encode.string "Escape" ) ]))
                    |> Event.expect Files.CloseViewer
            , \_ -> Tuple.first (Files.update Files.CloseViewer completed) |> Files.active |> Expect.equal Nothing
            ]
            ()
    , test "viewer Download stays open and can be repeated without Save" <| \_ ->
        let
            ( completed, _ ) =
                Files.update (Files.TransferReady 1 ready) started

            ( downloading, _ ) =
                Files.update Files.DownloadViewer completed

            ( ignoredCompletion, _ ) =
                Files.update (Files.DownloadStarted 2) downloading
        in
        Expect.all
            [ \_ ->
                Files.viewer completed
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "file-viewer-download" ]
                    |> Event.simulate Event.click
                    |> Event.expect Files.DownloadViewer
            , \_ -> Files.active downloading |> Expect.equal (Files.active completed)
            , \_ -> Files.active ignoredCompletion |> Expect.equal (Files.active completed)
            , \_ ->
                Files.viewer downloading
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.class "file-viewer-download", Selector.class "file-image" ]
                        , Query.hasNot [ Selector.class "file-save", Selector.text "Discard" ]
                        ]
            ]
            ()
    , test "Markdown has rendered and source controls and text has a cap notice" <| \_ ->
        let
            markdown =
                fileNamed "hostile.md" "text/markdown"

            ( loading, _ ) =
                Files.update (Files.Start "child" "call-1" markdown Files.View) (Files.init True)

            textReady =
                { ready | preview = Files.TextPreview { content = "# Hello", truncated = True } }

            ( completed, _ ) =
                Files.update (Files.TransferReady 1 textReady) loading
        in
        Files.viewer completed
            |> Query.fromHtml
            |> Expect.all
                [ Query.has [ Selector.class "file-markdown-rendered", Selector.attribute (Attr.attribute "aria-pressed" "true") ]
                , Query.has [ Selector.class "file-markdown-source", Selector.attribute (Attr.attribute "aria-pressed" "false") ]
                , Query.has [ Selector.class "file-truncated", Selector.text "Download" ]
                ]
    ]


applicationTests : List Test
applicationTests =
    [ test "the nested transcript starts a request with its own session id and never renders the token" <| \_ ->
        let
            model =
                loadedApp
        in
        App.view model
            |> Query.fromHtml
            |> Expect.all
                [ Query.find [ Selector.class "file-view" ]
                    >> Event.simulate Event.click
                    >> Event.expect (App.FilesMsg (Files.Start "child" "call-1" shared Files.View))
                , Query.hasNot [ Selector.text "never-render-this-token" ]
                ]
    , test "session switch and sign-out both forget active file state" <| \_ ->
        let
            ( transferring, _ ) =
                App.update (App.FilesMsg (Files.Start "child" "call-1" shared Files.View)) loadedApp

            ( switched, _ ) =
                App.update (App.SelectSession "root") transferring

            ( signedOut, _ ) =
                App.update App.SignOut transferring

            ( expired, _ ) =
                App.update App.AuthRequired transferring
        in
        Expect.all
            [ \_ -> Files.active transferring.files |> Maybe.map .sessionId |> Expect.equal (Just "child")
            , \_ -> Files.active switched.files |> Expect.equal Nothing
            , \_ -> Files.active signedOut.files |> Expect.equal Nothing
            , \_ -> Files.active expired.files |> Expect.equal Nothing
            , \_ -> Auth.isSignedOut expired.auth |> Expect.equal True
            ]
            ()
    ]


sha : String
sha =
    String.repeat 64 "a"


shared : Files.SharedFile
shared =
    { path = "/tmp/picture.png"
    , name = "picture.png"
    , title = Just "Quarterly report"
    , mimeType = "image/png"
    , size = 1234
    , sha256 = sha
    }


fileNamed : String -> String -> Files.SharedFile
fileNamed name mimeType =
    { shared | name = name, mimeType = mimeType, title = Nothing }


validDetails : Encode.Value
validDetails =
    detailsFor shared


detailsFor : Files.SharedFile -> Encode.Value
detailsFor file =
    Encode.object
        [ ( "file"
          , Encode.object
                ([ ( "path", Encode.string file.path )
                 , ( "name", Encode.string file.name )
                 , ( "mimeType", Encode.string file.mimeType )
                 , ( "size", Encode.int file.size )
                 , ( "sha256", Encode.string file.sha256 )
                 ]
                    ++ (case file.title of
                            Just title ->
                                [ ( "title", Encode.string title ) ]

                            Nothing ->
                                []
                       )
                )
          )
        ]


withFileField : String -> Encode.Value -> Encode.Value
withFileField field value =
    case Decode.decodeValue Decode.value validDetails of
        Ok _ ->
            let
                base =
                    [ ( "path", Encode.string shared.path )
                    , ( "name", Encode.string shared.name )
                    , ( "mimeType", Encode.string shared.mimeType )
                    , ( "size", Encode.int shared.size )
                    , ( "sha256", Encode.string shared.sha256 )
                    ]
            in
            Encode.object
                [ ( "file"
                  , Encode.object
                        (( field, value ) :: List.filter (\( key, _ ) -> key /= field) base)
                  )
                ]

        Err _ ->
            Encode.null


doneState : Protocol.ToolState
doneState =
    { toolCallId = "call-1"
    , toolName = "share_file"
    , status = Protocol.ToolDone
    , partial = Nothing
    , startedAt = 0
    , durationMs = Nothing
    }


result : Bool -> Encode.Value -> Protocol.Message
result isError details =
    Protocol.ToolResultMessage
        { toolCallId = "call-1"
        , toolName = "share_file"
        , content = [ Protocol.Text "Offered picture.png" ]
        , details = Just details
        , isError = isError
        , timestamp = Nothing
        }


ready : Files.ReadyData
ready =
    { changed = False
    , size = 1234
    , preview = Files.ObjectUrl "blob:safe-image"
    , note = Nothing
    , markdownRendered = True
    , imageFullSize = False
    }


started : Files.Model
started =
    Tuple.first (Files.update (Files.Start "child" "call-1" shared Files.View) (Files.init True))


loadedApp : App.Model
loadedApp =
    let
        ( initial, _ ) =
            App.init { sessionId = Nothing, token = Just "never-render-this-token", pdfViewerEnabled = True }

        ( selecting, _ ) =
            App.update (App.SelectSession "child") initial
    in
    Tuple.first (App.update (App.SnapshotLoaded "child" fileSnapshot) selecting)


fileSnapshot : Protocol.Snapshot
fileSnapshot =
    case Protocol.decodeSnapshot (jsonValue fileSnapshotJson) of
        Ok snapshot ->
            snapshot

        Err _ ->
            Debug.todo "valid file snapshot"


fileSnapshotJson : String
fileSnapshotJson =
    """
    {"meta":{"id":"child","name":"Nested agent","parentId":"root","status":"idle"},
     "messages":[
       {"role":"assistant","content":[{"type":"toolCall","id":"call-1","name":"share_file","arguments":{"path":"picture.png","title":"Quarterly report"}}]},
       {"role":"toolResult","toolCallId":"call-1","toolName":"share_file","isError":false,"content":[{"type":"text","text":"Offered picture.png"}],
        "details":{"file":{"path":"/tmp/picture.png","name":"picture.png","title":"Quarterly report","mimeType":"image/png","size":1234,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}
     ],"partial":null,"tools":[],"tasks":[],"queue":[],"seq":1}
    """


jsonValue : String -> Decode.Value
jsonValue json =
    Result.withDefault Encode.null (Decode.decodeString Decode.value json)
