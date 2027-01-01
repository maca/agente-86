module PiWebchat.App exposing
    ( Model
    , Msg(..)
    , Flags
    , init
    , initWithUrl
    , update
    , view
    , subscriptions
    )

{-| Browser application state and behavior.

# Application

@docs Model, Msg, Flags, init, initWithUrl, update, view, subscriptions

-}

import Browser
import Browser.Dom
import Browser.Navigation as Nav
import File exposing (File)
import File.Select as Select
import Html exposing (Html, aside, button, div, h2, header, input, label, li, main_, nav, span, text, ul)
import Html.Attributes exposing (attribute, class, classList, disabled, for, id, style, title, value)
import Html.Events exposing (onClick, onInput)
import Html.Lazy exposing (lazy, lazy5)
import Http
import Json.Decode as Decode
import Json.Encode as Encode
import Url
import Url.Builder
import PiWebchat.Approvals as Approvals
import PiWebchat.Auth as Auth
import PiWebchat.Composer as Composer
import PiWebchat.Files as Files
import PiWebchat.Ports as Ports
import PiWebchat.Protocol as Protocol exposing (SessionMeta, SessionStatus(..))
import PiWebchat.Session as Session
import PiWebchat.Tasks as Tasks
import PiWebchat.Transcript as Transcript
import Task
import Time


{-| A session event held while the selected snapshot is in flight.
-}
type alias BufferedEvent =
    { seq : Maybe Int
    , sessionId : Maybe String
    , event : Protocol.ServerEvent
    }


{-| The selected session and application chrome state.
-}
type alias Model =
    { auth : Auth.Auth
    , navKey : Maybe Nav.Key
    , current : Maybe Session.Session
    , sessions : List SessionMeta
    , composer : Composer.Model
    , thinkingExpanded : Bool
    , toolsExpanded : Bool
    , drawerOpen : Bool
    , taskDrawer : Tasks.Model
    , approvals : Approvals.Model
    , files : Files.Model
    , notice : Maybe Notice
    , preferredSession : Maybe String
    , loadingSession : Maybe String
    , failedSessions : List String
    , collapsedRoots : List String
    , eventBuffer : List BufferedEvent
    , lastSeq : Int
    , durable : Bool
    , durableChecked : Bool
    , creatingChat : Bool
    , pendingChat : Maybe String
    , renaming : Maybe RenameState
    , confirmDelete : Maybe String
    , deleting : Maybe String
    }


{-| An open rename editor for one chat.
-}
type alias RenameState =
    { sessionId : String
    , draft : String
    , busy : Bool
    }


{-| Flags supplied by the HTML shell.
-}
type alias Flags =
    { sessionId : Maybe String
    , token : Maybe String
    , pdfViewerEnabled : Bool
    }


type alias Notice =
    { level : Protocol.NoticeLevel
    , text : String
    }


{-| Application messages, including the SSE port payload.
-}
type Msg
    = ServerEvent Decode.Value
    | StreamOpened
    | SelectSession String
    | UrlRequested Browser.UrlRequest
    | UrlChanged Url.Url
    | ToggleDrawer
    | ToggleRoot String
    | ToggleThinking
    | ToggleTools
    | TasksMsg Tasks.Msg
    | ApprovalsMsg Approvals.Msg
    | FilesMsg Files.Msg
    | JumpTo String
    | NoOp
    | DismissNotice
    | ComposerMsg Composer.Msg
    | FilesUploaded String (Maybe String) (Result RequestError (List String))
    | SnapshotLoaded String Protocol.Snapshot
    | SnapshotFailed String String
    | CommandSent
    | CommandFailed String
    | DurableChecked Bool
    | NewChat
    | ChatCreated (Result String String)
    | ChatOpened (Result String ())
    | ResearchChanged (Result String ())
    | StartRename String
    | RenameDraftChanged String
    | SubmitRename
    | CancelRename
    | RenameSaved String (Result String ())
    | RequestDelete String
    | CancelDelete
    | ConfirmDelete String
    | DeleteFinished String (Result String ())
    | AuthMsg Auth.Msg
    | PasskeyRegister
    | PasskeyResult Decode.Value
    | AuthRequired
    | SessionExpired
    | SignOut
    | OverlayBack String


{-| Start with no selection and optionally request the URL session. -}
init : Flags -> ( Model, Cmd Msg )
init flags =
    initModel flags flags.sessionId Nothing


{-| Start from the browser URL, keeping the navigation key for session links. -}
initWithUrl : Flags -> Url.Url -> Nav.Key -> ( Model, Cmd Msg )
initWithUrl flags url navKey =
    let
        target =
            case routeTarget url of
                Just value ->
                    Just value

                Nothing ->
                    flags.sessionId
    in
    initModel flags target (Just navKey)


initModel : Flags -> Maybe String -> Maybe Nav.Key -> ( Model, Cmd Msg )
initModel flags preferredSession navKey =
    let
        model =
            { auth = Auth.init flags.token
            , navKey = navKey
            , current = Nothing
            , sessions = []
            , composer = Composer.init
            , thinkingExpanded = False
            , toolsExpanded = False
            , drawerOpen = False
            , taskDrawer = Tasks.init
            , approvals = Approvals.init
            , files = Files.init flags.pdfViewerEnabled
            , notice = Nothing
            , preferredSession = preferredSession
            , loadingSession = Nothing
            , failedSessions = []
            , collapsedRoots = []
            , eventBuffer = []
            , lastSeq = 0
            , durable = False
            , durableChecked = False
            , creatingChat = False
            , pendingChat = Nothing
            , renaming = Nothing
            , confirmDelete = Nothing
            , deleting = Nothing
            }

        ( ready, durableCmd ) =
            maybeCheckDurable model

        ( selected, cmd ) =
            ensureSelection ready
    in
    ( selected, Cmd.batch [ durableCmd, cmd, Task.perform (ApprovalsMsg << Approvals.SetZone) Time.here ] )


{-| Reduce one application message. -}
update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        ServerEvent value ->
            case Approvals.decodeEvent value of
                Just prompts ->
                    ( { model | approvals = Approvals.setPrompts prompts model.approvals }, Cmd.none )

                Nothing ->
                    case Protocol.decodeServerEvent value of
                        Ok event ->
                            handleServerEvent event model

                        Err _ ->
                            ( model, Cmd.none )

        ApprovalsMsg approvalsMsg ->
            let
                ( approvals, cmd ) =
                    Approvals.update (Auth.headers model.auth) approvalsMsg model.approvals
            in
            ( { model | approvals = approvals }, Cmd.map ApprovalsMsg cmd )

        FilesMsg filesMsg ->
            let
                ( files, cmd ) =
                    Files.update filesMsg model.files
            in
            ( { model | files = files }, Cmd.map FilesMsg cmd )

        JumpTo elementId ->
            ( model
            , Browser.Dom.getElement elementId
                |> Task.andThen (\found -> Browser.Dom.setViewport 0 (found.element.y - found.viewport.height / 3))
                |> Task.attempt (\_ -> NoOp)
            )

        NoOp ->
            ( model, Cmd.none )

        StreamOpened ->
            let
                opened =
                    { model | auth = Auth.streamOpened model.auth }

                ( ready, durableCmd ) =
                    maybeCheckDurable opened
            in
            case ready.current of
                Just session ->
                    let
                        ( updated, cmd ) =
                            resyncSession (Session.id session) ready
                    in
                    ( updated, Cmd.batch [ durableCmd, cmd ] )

                Nothing ->
                    let
                        ( selected, cmd ) =
                            ensureSelection ready
                    in
                    ( selected, Cmd.batch [ durableCmd, cmd ] )

        SelectSession id ->
            selectSession id model

        UrlRequested request ->
            case request of
                Browser.Internal url ->
                    case model.navKey of
                        Just key ->
                            ( model, Nav.pushUrl key (Url.toString url) )

                        Nothing ->
                            ( model, Cmd.none )

                Browser.External href ->
                    ( model, Nav.load href )

        UrlChanged url ->
            handleUrlChanged url model

        ToggleRoot id ->
            ( { model
                | collapsedRoots =
                    if List.member id model.collapsedRoots then
                        List.filter (\rootId -> rootId /= id) model.collapsedRoots

                    else
                        id :: model.collapsedRoots
              }
            , Cmd.none
            )

        ToggleDrawer ->
            let
                opening =
                    not model.drawerOpen

                taskDrawer =
                    if opening then
                        Tasks.update Tasks.CloseDrawer model.taskDrawer

                    else
                        model.taskDrawer
            in
            ( { model | drawerOpen = opening, taskDrawer = taskDrawer }, Cmd.none )

        TasksMsg taskMsg ->
            let
                taskDrawer =
                    Tasks.update taskMsg model.taskDrawer
            in
            ( { model
                | taskDrawer = taskDrawer
                , drawerOpen =
                    if Tasks.isOpen taskDrawer then
                        False

                    else
                        model.drawerOpen
              }
            , Cmd.none
            )

        ToggleThinking ->
            ( { model | thinkingExpanded = not model.thinkingExpanded }, Cmd.none )

        ToggleTools ->
            ( { model | toolsExpanded = not model.toolsExpanded }, Cmd.none )

        DismissNotice ->
            ( { model | notice = Nothing }, Cmd.none )

        ComposerMsg composerMsg ->
            updateComposer composerMsg model

        SnapshotLoaded id snapshot ->
            snapshotLoaded id snapshot model

        SnapshotFailed id err ->
            snapshotFailed id err model

        FilesUploaded sessionId mode result ->
            filesUploaded sessionId mode result model

        CommandSent ->
            ( model, Cmd.none )

        CommandFailed err ->
            ( setNotice Protocol.NoticeError err model, Cmd.none )

        DurableChecked durable ->
            ( { model | durable = durable }, Cmd.none )

        NewChat ->
            if model.durable && not model.creatingChat then
                ( { model | creatingChat = True }, createChatRequest model.auth )

            else
                ( model, Cmd.none )

        ChatCreated result ->
            case result of
                Ok id ->
                    selectPendingChat { model | creatingChat = False, pendingChat = Just id }

                Err err ->
                    ( setNotice Protocol.NoticeError ("Could not create chat: " ++ err) { model | creatingChat = False }, Cmd.none )

        ChatOpened result ->
            case result of
                Ok () ->
                    ( model, Cmd.none )

                Err err ->
                    ( setNotice Protocol.NoticeError ("Could not open chat: " ++ err) model, Cmd.none )

        ResearchChanged result ->
            case result of
                Ok () ->
                    ( model, Cmd.none )

                Err err ->
                    ( setNotice Protocol.NoticeError ("Could not update research: " ++ err) model, Cmd.none )

        StartRename id ->
            case findMeta id model.sessions of
                Just meta ->
                    ( { model
                        | renaming = Just { sessionId = id, draft = sessionName meta, busy = False }
                        , confirmDelete = Nothing
                      }
                    , Cmd.none
                    )

                Nothing ->
                    ( model, Cmd.none )

        RenameDraftChanged draft ->
            case model.renaming of
                Just state ->
                    ( { model | renaming = Just { state | draft = draft } }, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        SubmitRename ->
            case model.renaming of
                Just state ->
                    if state.busy || String.isEmpty (String.trim state.draft) then
                        ( model, Cmd.none )

                    else
                        ( { model | renaming = Just { state | busy = True } }
                        , patchChatRequest model.auth
                            state.sessionId
                            (Encode.object [ ( "title", Encode.string (String.trim state.draft) ) ])
                            (RenameSaved state.sessionId)
                        )

                Nothing ->
                    ( model, Cmd.none )

        CancelRename ->
            ( { model | renaming = Nothing }, Cmd.none )

        RenameSaved id result ->
            case result of
                Ok () ->
                    case model.renaming of
                        Just state ->
                            if state.sessionId == id then
                                ( { model | renaming = Nothing }, Cmd.none )

                            else
                                ( model, Cmd.none )

                        Nothing ->
                            ( model, Cmd.none )

                Err err ->
                    let
                        renaming =
                            case model.renaming of
                                Just state ->
                                    if state.sessionId == id then
                                        Just { state | busy = False }

                                    else
                                        model.renaming

                                Nothing ->
                                    Nothing
                    in
                    ( setNotice Protocol.NoticeError ("Could not rename chat: " ++ err) { model | renaming = renaming }
                    , Cmd.none
                    )

        RequestDelete id ->
            ( { model | confirmDelete = Just id, renaming = Nothing }, Cmd.none )

        CancelDelete ->
            if model.deleting == Nothing then
                ( { model | confirmDelete = Nothing }, Cmd.none )

            else
                ( model, Cmd.none )

        ConfirmDelete id ->
            if model.deleting == Nothing then
                ( { model | deleting = Just id }
                , deleteChatRequest model.auth id (DeleteFinished id)
                )

            else
                ( model, Cmd.none )

        DeleteFinished id result ->
            let
                deleting =
                    if model.deleting == Just id then
                        Nothing

                    else
                        model.deleting
            in
            case result of
                Ok () ->
                    ( { model
                        | confirmDelete =
                            if model.confirmDelete == Just id then
                                Nothing

                            else
                                model.confirmDelete
                        , deleting = deleting
                      }
                    , Cmd.none
                    )

                Err err ->
                    ( setNotice Protocol.NoticeError ("Could not delete chat: " ++ err) { model | deleting = deleting }
                    , Cmd.none
                    )

        AuthMsg Auth.PasskeyLogin ->
            ( model, Ports.passkeyRequest (Encode.object [ ( "action", Encode.string "login" ) ]) )

        PasskeyRegister ->
            ( { model
                | drawerOpen = False
                , notice = Just { level = Protocol.NoticeInfo, text = "Waiting for the Android fingerprint prompt…" }
              }
            , Ports.passkeyRequest (Encode.object [ ( "action", Encode.string "register" ) ])
            )

        PasskeyResult value ->
            handlePasskeyResult value model

        AuthMsg authMsg ->
            let
                ( auth, cmd, issued ) =
                    Auth.update authMsg model.auth

                ( ready, durableCmd ) =
                    maybeCheckDurable { model | auth = auth }
            in
            ( ready
            , Cmd.batch
                [ Cmd.map AuthMsg cmd
                , durableCmd
                , case issued of
                    Just bearer ->
                        Ports.sessionToken (Just bearer)

                    Nothing ->
                        Cmd.none
                ]
            )

        AuthRequired ->
            ( signedOut (Auth.required model.auth) model, Cmd.map FilesMsg Files.cancelAll )

        SessionExpired ->
            ( signedOut (Auth.required model.auth) model
            , Cmd.batch [ Ports.sessionToken Nothing, Cmd.map FilesMsg Files.cancelAll ]
            )

        SignOut ->
            ( signedOut (Auth.required (Auth.init Nothing)) model
            , Cmd.batch
                [ Auth.logoutRequest model.auth NoOp
                , Ports.sessionToken Nothing
                , Cmd.map FilesMsg Files.cancelAll
                ]
            )

        OverlayBack overlay ->
            closeOverlay overlay model


{-| The shell's Back and Escape routes close the top overlay. -}
closeOverlay : String -> Model -> ( Model, Cmd Msg )
closeOverlay overlay model =
    case overlay of
        "sessions" ->
            ( { model | drawerOpen = False }, Cmd.none )

        "tasks" ->
            ( { model | taskDrawer = Tasks.update Tasks.CloseDrawer model.taskDrawer }, Cmd.none )

        "file" ->
            let
                ( files, cmd ) =
                    Files.update Files.CloseViewer model.files
            in
            ( { model | files = files }, Cmd.map FilesMsg cmd )

        _ ->
            ( model, Cmd.none )


handlePasskeyResult : Decode.Value -> Model -> ( Model, Cmd Msg )
handlePasskeyResult value model =
    let
        text field =
            Decode.decodeValue (Decode.field field Decode.string) value
                |> Result.toMaybe

        ok =
            Decode.decodeValue (Decode.field "ok" Decode.bool) value
                |> Result.withDefault False

        action =
            text "action"
    in
    case action of
        Just "login" ->
            if ok then
                case text "token" of
                    Just issued ->
                        let
                            ( auth, authCmd, issuedToken ) =
                                Auth.update (Auth.LoggedIn (Ok issued)) model.auth

                            ( ready, durableCmd ) =
                                maybeCheckDurable { model | auth = auth }
                        in
                        ( ready
                        , Cmd.batch
                            [ Cmd.map AuthMsg authCmd
                            , durableCmd
                            , case issuedToken of
                                Just bearer ->
                                    Ports.sessionToken (Just bearer)

                                Nothing ->
                                    Cmd.none
                            ]
                        )

                    Nothing ->
                        ( setNotice Protocol.NoticeError "Passkey login returned no token." model, Cmd.none )

            else
                let
                    ( auth, _, _ ) =
                        Auth.update (Auth.PasskeyFailed (Maybe.withDefault "Fingerprint unlock failed." (text "error"))) model.auth
                in
                ( { model | auth = auth }, Cmd.none )

        Just "register" ->
            if ok then
                ( setNotice Protocol.NoticeInfo "Fingerprint passkey added." model, Cmd.none )

            else
                ( setNotice Protocol.NoticeError ("Could not add fingerprint: " ++ Maybe.withDefault "unknown error" (text "error")) model, Cmd.none )

        _ ->
            ( model, Cmd.none )


{-| Nothing read under the old session stays on screen; the place and the
view toggles do, for the next sign-in.
-}
signedOut : Auth.Auth -> Model -> Model
signedOut auth model =
    { model
        | auth = auth
        , current = Nothing
        , sessions = []
        , composer = Composer.init
        , drawerOpen = False
        , taskDrawer = Tasks.init
        , approvals = Approvals.clear model.approvals
        , files = Files.clear model.files
        , notice = Nothing
        , preferredSession =
            case model.current of
                Just session ->
                    Just (Session.id session)

                Nothing ->
                    model.preferredSession
        , loadingSession = Nothing
        , failedSessions = []
        , eventBuffer = []
        , lastSeq = 0
        , durable = False
        , durableChecked = False
        , creatingChat = False
        , pendingChat = Nothing
        , renaming = Nothing
        , confirmDelete = Nothing
        , deleting = Nothing
    }


{-| The HTML shell owns the port; approvals add a clock while prompts are pending.
-}
subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.map ApprovalsMsg (Approvals.subscriptions model.approvals)


ensureSelection : Model -> ( Model, Cmd Msg )
ensureSelection model =
    case model.current of
        Just _ ->
            ( model, Cmd.none )

        Nothing ->
            case model.loadingSession of
                Just _ ->
                    ( model, Cmd.none )

                Nothing ->
                    case autoSelection model of
                        Just id ->
                            startSnapshot id model

                        Nothing ->
                            ( model, Cmd.none )


autoSelection : Model -> Maybe String
autoSelection model =
    case model.preferredSession of
        Just target ->
            if List.member target model.failedSessions then
                firstSelectable model

            else
                case resolveSession target model.sessions of
                    Just id ->
                        case findMeta id model.sessions of
                            Just meta ->
                                if isSubsession meta then
                                    firstSelectable model

                                else
                                    Just meta.id

                            Nothing ->
                                Just id

                    Nothing ->
                        if List.isEmpty model.sessions then
                            Nothing

                        else
                            firstSelectable model

        Nothing ->
            firstSelectable model


resolveSession : String -> List SessionMeta -> Maybe String
resolveSession target metas =
    if List.any (\meta -> meta.id == target) metas then
        Just target

    else
        let
            wanted =
                normalizeId target

            matches =
                List.filter (\meta -> String.startsWith wanted (normalizeId meta.id)) metas
        in
        if String.isEmpty wanted then
            Nothing

        else
            case matches of
                meta :: _ ->
                    Just meta.id

                [] ->
                    Nothing


normalizeId : String -> String
normalizeId value =
    value
        |> String.toLower
        |> String.filter Char.isAlphaNum


shortId : String -> String
shortId value =
    String.left 12 (normalizeId value)


slugify : String -> String
slugify value =
    let
        add char acc =
            if Char.isAlphaNum char then
                acc ++ String.fromChar (Char.toLower char)

            else if String.isEmpty acc || String.endsWith "-" acc then
                acc

            else
                acc ++ "-"

        built =
            List.foldl add "" (String.toList value)
    in
    if String.endsWith "-" built then
        String.dropRight 1 built

    else
        built


sessionPath : SessionMeta -> String
sessionPath meta =
    let
        slug =
            Maybe.map slugify meta.name
                |> Maybe.withDefault ""
    in
    "/"
        ++ shortId meta.id
        ++ (if String.isEmpty slug then
                ""

            else
                "-" ++ slug
           )


routeTarget : Url.Url -> Maybe String
routeTarget url =
    let
        segments =
            String.split "/" url.path
                |> List.filter (not << String.isEmpty)
    in
    case segments of
        [ segment ] ->
            List.head (String.split "-" segment)
                |> Maybe.map (String.trim)

        _ ->
            queryParam "session" url


queryParam : String -> Url.Url -> Maybe String
queryParam key url =
    Maybe.withDefault "" url.query
        |> String.split "&"
        |> List.filterMap
            (\part ->
                case String.split "=" part of
                    name :: value :: _ ->
                        if name == key then
                            Just value

                        else
                            Nothing

                    _ ->
                        Nothing
            )
        |> List.head


urlForSession : Model -> SessionMeta -> Cmd Msg
urlForSession model meta =
    case model.navKey of
        Just key ->
            Nav.replaceUrl key (sessionPath meta)

        Nothing ->
            Cmd.none


firstSelectable : Model -> Maybe String
firstSelectable model =
    model.sessions
        |> List.filter (\meta -> canAutoSelect meta && not (List.member meta.id model.failedSessions))
        |> sortSessions
        |> List.head
        |> Maybe.map (\meta -> meta.id)


canAutoSelect : SessionMeta -> Bool
canAutoSelect meta =
    not (isSubsession meta) && meta.controllable && (meta.status == Idle || meta.status == Running)


isSubsession : SessionMeta -> Bool
isSubsession meta =
    meta.parentId /= Nothing || meta.agentId /= Nothing


canControl : SessionMeta -> Bool
canControl meta =
    meta.controllable && not (isUnavailable meta.status)


noCapabilities : Protocol.SessionCapabilities
noCapabilities =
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


effectiveCapabilities : SessionMeta -> Protocol.SessionCapabilities
effectiveCapabilities meta =
    if canControl meta then
        meta.capabilities

    else
        { noCapabilities
            | research = meta.capabilities.research
            , rename = meta.capabilities.rename
            , delete = meta.capabilities.delete
        }


isUnavailable : SessionStatus -> Bool
isUnavailable status =
    status == Offline || status == Ended


startSnapshot : String -> Model -> ( Model, Cmd Msg )
startSnapshot id model =
    ( { model
        | loadingSession = Just id
        , eventBuffer = []
        , lastSeq = 0
      }
    , Cmd.batch
        [ snapshotRequest model.auth id
        , if model.durable then
            openChatRequest model.auth id

          else
            Cmd.none
        ]
    )


resyncSession : String -> Model -> ( Model, Cmd Msg )
resyncSession id model =
    ( { model
        | loadingSession = Just id
        , eventBuffer = []
        , lastSeq = 0
      }
    , snapshotRequest model.auth id
    )


selectSession : String -> Model -> ( Model, Cmd Msg )
selectSession id model =
    let
        ( selected, cmd ) =
            openSession id model

        navigation =
            case ( model.navKey, findMeta id model.sessions ) of
                ( Just key, Just meta ) ->
                    Nav.pushUrl key (sessionPath meta)

                _ ->
                    Cmd.none
    in
    ( selected, Cmd.batch [ cmd, navigation ] )


openSession : String -> Model -> ( Model, Cmd Msg )
openSession id model =
    let
        cleared =
            { model
                | current = Nothing
                , preferredSession = Nothing
                , failedSessions = List.filter (\failedId -> failedId /= id) model.failedSessions
                , drawerOpen = False
                , taskDrawer = Tasks.init
                , files = Files.clear model.files
                , notice = Nothing
                , collapsedRoots = model.collapsedRoots
            }
        ( selected, cmd ) =
            startSnapshot id cleared
    in
    ( selected, Cmd.batch [ cmd, Cmd.map FilesMsg Files.cancelAll ] )


handleUrlChanged : Url.Url -> Model -> ( Model, Cmd Msg )
handleUrlChanged url model =
    case routeTarget url of
        Just target ->
            case resolveSession target model.sessions of
                Just id ->
                    if Maybe.map Session.id model.current == Just id || model.loadingSession == Just id then
                        ( model, Cmd.none )

                    else
                        openSession id model

                Nothing ->
                    ensureSelection { model | preferredSession = Just target }

        Nothing ->
            ( model, Cmd.none )


{-| A request the daemon refused for want of a live session, or failed.
-}
type RequestError
    = Unauthorized
    | Failed String


apiRequest : Auth.Auth -> String -> String -> Http.Body -> Http.Expect Msg -> Cmd Msg
apiRequest auth method url body expect =
    Http.request
        { method = method
        , headers = Auth.headers auth
        , url = url
        , body = body
        , expect = expect
        , timeout = Nothing
        , tracker = Nothing
        }


unauthorized : (Http.Response String -> Result String a) -> Http.Response String -> Result RequestError a
unauthorized decode response =
    case response of
        Http.BadStatus_ metadata _ ->
            if metadata.statusCode == 401 then
                Err Unauthorized

            else
                Result.mapError Failed (decode response)

        _ ->
            Result.mapError Failed (decode response)


maybeCheckDurable : Model -> ( Model, Cmd Msg )
maybeCheckDurable model =
    if Auth.isSignedIn model.auth && not model.durableChecked then
        ( { model | durableChecked = True }, durableRequest model.auth )

    else
        ( model, Cmd.none )


durableRequest : Auth.Auth -> Cmd Msg
durableRequest auth =
    apiRequest auth
        "GET"
        "/api/durable"
        Http.emptyBody
        (Http.expectStringResponse
            (\result ->
                case result of
                    Ok durable ->
                        DurableChecked durable

                    Err Unauthorized ->
                        SessionExpired

                    Err (Failed _) ->
                        DurableChecked False
            )
            (unauthorized durableResult)
        )


durableResult : Http.Response String -> Result String Bool
durableResult response =
    case response of
        Http.GoodStatus_ _ body ->
            Ok (Protocol.decodeDurable body)

        Http.BadStatus_ _ _ ->
            Ok False

        Http.BadUrl_ _ ->
            Ok False

        Http.Timeout_ ->
            Ok False

        Http.NetworkError_ ->
            Ok False


selectPendingChat : Model -> ( Model, Cmd Msg )
selectPendingChat model =
    case model.pendingChat of
        Just id ->
            if List.any (\meta -> meta.id == id) model.sessions then
                if Maybe.map Session.id model.current == Just id || model.loadingSession == Just id then
                    ( { model | pendingChat = Nothing }, Cmd.none )

                else
                    selectSession id { model | pendingChat = Nothing }

            else if model.durable then
                ( model, Cmd.none )

            else
                ( { model | pendingChat = Nothing }, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


snapshotRequest : Auth.Auth -> String -> Cmd Msg
snapshotRequest auth id =
    apiRequest auth
        "GET"
        ("/api/snapshot?session=" ++ Url.percentEncode id)
        Http.emptyBody
        (Http.expectStringResponse
            (\result ->
                case result of
                    Ok snapshot ->
                        SnapshotLoaded id snapshot

                    Err Unauthorized ->
                        SessionExpired

                    Err (Failed err) ->
                        SnapshotFailed id err
            )
            (unauthorized snapshotResult)
        )


snapshotResult : Http.Response String -> Result String Protocol.Snapshot
snapshotResult response =
    case response of
        Http.GoodStatus_ _ body ->
            decodeSnapshotBody body

        Http.BadStatus_ metadata body ->
            Err (responseError body ("Snapshot request failed (HTTP " ++ String.fromInt metadata.statusCode ++ ")."))

        Http.BadUrl_ url ->
            Err ("Invalid snapshot URL: " ++ url)

        Http.Timeout_ ->
            Err "Snapshot request timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."


decodeSnapshotBody : String -> Result String Protocol.Snapshot
decodeSnapshotBody body =
    Decode.decodeString Decode.value body
        |> Result.mapError Decode.errorToString
        |> Result.andThen Protocol.decodeSnapshot


commandRequest : Auth.Auth -> Protocol.Command -> Cmd Msg
commandRequest auth cmd =
    apiRequest auth
        "POST"
        "/api/command"
        (Http.jsonBody (Protocol.encodeCommand cmd))
        (Http.expectStringResponse
            (\result ->
                case result of
                    Ok _ ->
                        CommandSent

                    Err Unauthorized ->
                        SessionExpired

                    Err (Failed err) ->
                        CommandFailed err
            )
            (unauthorized commandResult)
        )


commandResult : Http.Response String -> Result String ()
commandResult response =
    case response of
        Http.GoodStatus_ _ body ->
            case Decode.decodeString commandResponseDecoder body of
                Ok (Just err) ->
                    Err err

                Ok Nothing ->
                    Ok ()

                Err err ->
                    Err (Decode.errorToString err)

        Http.BadStatus_ metadata body ->
            Err (responseError body ("Command failed (HTTP " ++ String.fromInt metadata.statusCode ++ ")."))

        Http.BadUrl_ url ->
            Err ("Invalid command URL: " ++ url)

        Http.Timeout_ ->
            Err "Command request timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."


commandResponseDecoder : Decode.Decoder (Maybe String)
commandResponseDecoder =
    Decode.map2
        (\ok err ->
            if ok then
                Nothing

            else
                Just (Maybe.withDefault "Command failed." err)
        )
        (Decode.field "ok" Decode.bool)
        (Decode.maybe (Decode.field "error" Decode.string))


responseError : String -> String -> String
responseError body fallback =
    case Decode.decodeString (Decode.field "error" Decode.string) body of
        Ok message ->
            message

        Err _ ->
            fallback


createChatRequest : Auth.Auth -> Cmd Msg
createChatRequest auth =
    apiRequest auth
        "POST"
        "/api/durable/chats"
        (Http.jsonBody (Encode.object []))
        (Http.expectStringResponse
            (\result ->
                case result of
                    Ok id ->
                        ChatCreated (Ok id)

                    Err Unauthorized ->
                        SessionExpired

                    Err (Failed err) ->
                        ChatCreated (Err err)
            )
            (unauthorized createChatResult)
        )


createChatResult : Http.Response String -> Result String String
createChatResult response =
    case response of
        Http.GoodStatus_ _ body ->
            case Decode.decodeString (Decode.field "id" Decode.string) body of
                Ok id ->
                    Ok id

                Err _ ->
                    Err "The server sent an unexpected answer."

        Http.BadStatus_ metadata body ->
            Err (responseError body ("Request failed (HTTP " ++ String.fromInt metadata.statusCode ++ ")."))

        Http.BadUrl_ url ->
            Err ("Invalid chat URL: " ++ url)

        Http.Timeout_ ->
            Err "Request timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."


apiMutation : Auth.Auth -> String -> String -> Http.Body -> (Result String () -> Msg) -> Cmd Msg
apiMutation auth method url body toMsg =
    apiRequest auth method url body
        (Http.expectStringResponse
            (\result ->
                case result of
                    Ok () ->
                        toMsg (Ok ())

                    Err Unauthorized ->
                        SessionExpired

                    Err (Failed err) ->
                        toMsg (Err err)
            )
            (unauthorized unitResult)
        )


unitResult : Http.Response String -> Result String ()
unitResult response =
    case response of
        Http.GoodStatus_ _ _ ->
            Ok ()

        Http.BadStatus_ metadata body ->
            Err (responseError body ("Request failed (HTTP " ++ String.fromInt metadata.statusCode ++ ")."))

        Http.BadUrl_ url ->
            Err ("Invalid URL: " ++ url)

        Http.Timeout_ ->
            Err "Request timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."


openChatRequest : Auth.Auth -> String -> Cmd Msg
openChatRequest auth id =
    apiMutation auth
        "POST"
        ("/api/durable/chats/" ++ Url.percentEncode id ++ "/open")
        (Http.jsonBody (Encode.object []))
        ChatOpened


patchChatRequest : Auth.Auth -> String -> Encode.Value -> (Result String () -> Msg) -> Cmd Msg
patchChatRequest auth id fields toMsg =
    apiMutation auth
        "PATCH"
        ("/api/durable/chats/" ++ Url.percentEncode id)
        (Http.jsonBody fields)
        toMsg


deleteChatRequest : Auth.Auth -> String -> (Result String () -> Msg) -> Cmd Msg
deleteChatRequest auth id toMsg =
    apiMutation auth
        "DELETE"
        ("/api/durable/chats/" ++ Url.percentEncode id)
        Http.emptyBody
        toMsg


updateResearch : Bool -> Model -> ( Model, Cmd Msg )
updateResearch enabled model =
    case model.current of
        Nothing ->
            ( setNotice Protocol.NoticeError "Select a session first." model, Cmd.none )

        Just session ->
            let
                meta =
                    Session.meta session
            in
            if meta.capabilities.research then
                ( model
                , patchChatRequest model.auth
                    (Session.id session)
                    (Encode.object [ ( "research", Encode.bool enabled ) ])
                    ResearchChanged
                )

            else
                ( model, Cmd.none )


updateComposer : Composer.Msg -> Model -> ( Model, Cmd Msg )
updateComposer msg model =
    case msg of
        Composer.DraftChanged draft ->
            ( updateDraft (\composer -> { composer | draft = draft }) model, Cmd.none )

        Composer.PickFiles ->
            ( model, Select.files [] (\first rest -> ComposerMsg (Composer.FilesAdded (first :: rest))) )

        Composer.FilesAdded files ->
            ( addFiles files model, Cmd.none )

        Composer.RemoveFile index ->
            ( updateDraft
                (\composer ->
                    { composer | files = List.take index composer.files ++ List.drop (index + 1) composer.files }
                )
                model
            , Cmd.none
            )

        Composer.Prompt mode ->
            sendPrompt mode model

        Composer.Abort ->
            sendAction Protocol.Abort model

        Composer.Compact ->
            sendAction (Protocol.Compact Nothing) model

        Composer.ClearQueue ->
            sendAction Protocol.ClearQueue model

        Composer.New ->
            sendAction Protocol.New model

        Composer.ModelChanged modelName ->
            sendAction (Protocol.SetModel modelName) model

        Composer.ThinkingChanged level ->
            sendAction (Protocol.SetThinking level) model

        Composer.ResearchToggled enabled ->
            updateResearch enabled model

        Composer.NoOp ->
            ( model, Cmd.none )


updateDraft : (Composer.Model -> Composer.Model) -> Model -> Model
updateDraft change model =
    if model.composer.uploading then
        model

    else
        { model | composer = change model.composer }


addFiles : List File -> Model -> Model
addFiles files model =
    let
        ( accepted, refused ) =
            List.partition (\file -> File.size file <= Composer.maxFileBytes) files

        added =
            updateDraft (\composer -> { composer | files = composer.files ++ accepted }) model
    in
    if List.isEmpty refused then
        added

    else
        setNotice Protocol.NoticeError
            ("Files are limited to 50 MB: " ++ String.join ", " (List.map File.name refused))
            added


uploadFiles : Auth.Auth -> String -> List File -> Task.Task RequestError (List String)
uploadFiles auth sessionId files =
    files
        |> List.map (uploadFile auth sessionId)
        |> Task.sequence


uploadFile : Auth.Auth -> String -> File -> Task.Task RequestError String
uploadFile auth sessionId file =
    Http.task
        { method = "POST"
        , headers = Auth.headers auth
        , url =
            Url.Builder.absolute [ "api", "upload" ]
                [ Url.Builder.string "session" sessionId
                , Url.Builder.string "name" (File.name file)
                ]
        , body = Http.fileBody file
        , resolver = Http.stringResolver (unauthorized (uploadResult (File.name file)))
        , timeout = Nothing
        }


uploadResult : String -> Http.Response String -> Result String String
uploadResult name response =
    case response of
        Http.GoodStatus_ _ body ->
            Decode.decodeString (Decode.field "path" Decode.string) body
                |> Result.mapError (\_ -> "Could not upload " ++ name ++ ": unexpected response.")

        Http.BadStatus_ metadata body ->
            Err
                ("Could not upload "
                    ++ name
                    ++ ": "
                    ++ responseError body ("HTTP " ++ String.fromInt metadata.statusCode)
                )

        _ ->
            Err ("Could not upload " ++ name ++ ": the server could not be reached.")


filesUploaded : String -> Maybe String -> Result RequestError (List String) -> Model -> ( Model, Cmd Msg )
filesUploaded sessionId mode result model =
    let
        composer =
            model.composer

        idle =
            { model | composer = { composer | uploading = False } }
    in
    if not composer.uploading then
        ( model, Cmd.none )

    else
        case result of
            Ok paths ->
                ( { model | composer = Composer.init }
                , commandRequest model.auth
                    (Protocol.command sessionId (Protocol.Prompt (Composer.promptText composer.draft paths) mode))
                )

            Err Unauthorized ->
                update SessionExpired idle

            Err (Failed err) ->
                ( setNotice Protocol.NoticeError err idle, Cmd.none )


sendPrompt : Maybe String -> Model -> ( Model, Cmd Msg )
sendPrompt mode model =
    case model.current of
        Nothing ->
            ( setNotice Protocol.NoticeError "Select a session first." model, Cmd.none )

        Just session ->
            let
                composer =
                    model.composer

                draft =
                    composer.draft
            in
            if composer.uploading || (String.trim draft == "" && List.isEmpty composer.files) then
                ( model, Cmd.none )

            else
                let
                    routingMode =
                        case ( mode, (Session.meta session).status ) of
                            ( Nothing, Running ) ->
                                Just "steer"

                            _ ->
                                mode

                    sessionId =
                        Session.id session
                in
                if List.isEmpty composer.files then
                    ( { model | composer = Composer.init }
                    , commandRequest model.auth (Protocol.command sessionId (Protocol.Prompt draft routingMode))
                    )

                else
                    ( { model | composer = { composer | uploading = True } }
                    , uploadFiles model.auth sessionId composer.files
                        |> Task.attempt (FilesUploaded sessionId routingMode)
                    )


sendAction : Protocol.CommandAction -> Model -> ( Model, Cmd Msg )
sendAction action model =
    case model.current of
        Nothing ->
            ( setNotice Protocol.NoticeError "Select a session first." model, Cmd.none )

        Just session ->
            let
                cmd =
                    Protocol.command (Session.id session) action
            in
            ( model, commandRequest model.auth cmd )


handleServerEvent : Protocol.ServerEvent -> Model -> ( Model, Cmd Msg )
handleServerEvent event model =
    case event of
        Protocol.Sequenced seq inner ->
            handleSequenced (Just seq) inner model

        _ ->
            handleSequenced Nothing event model


handleSequenced : Maybe Int -> Protocol.ServerEvent -> Model -> ( Model, Cmd Msg )
handleSequenced maybeSeq event model =
    let
        sessionId =
            eventSessionId event

        buffering =
            case ( model.loadingSession, sessionId ) of
                ( Just loading, Just targetId ) ->
                    loading == targetId && isBufferable event

                _ ->
                    False

        stale =
            case ( maybeSeq, sessionId, model.loadingSession ) of
                ( Just seq, Just targetId, Nothing ) ->
                    case model.current of
                        Just session ->
                            Session.id session == targetId && seq <= model.lastSeq

                        Nothing ->
                            False

                _ ->
                    False
    in
    if buffering then
        let
            entry =
                { seq = maybeSeq
                , sessionId = sessionId
                , event = event
                }
        in
        ( { model | eventBuffer = capBuffer (model.eventBuffer ++ [ entry ]) }, Cmd.none )

    else if stale then
        ( model, Cmd.none )

    else
        let
            ( updated, cmd ) =
                dispatchServerEvent event model

            advanced =
                advanceSeq maybeSeq sessionId updated
        in
        ( advanced, cmd )


dispatchServerEvent : Protocol.ServerEvent -> Model -> ( Model, Cmd Msg )
dispatchServerEvent event model =
    case event of
        Protocol.Sessions metas ->
            sessionsEvent metas model

        Protocol.Meta id meta ->
            metaEvent id meta model

        Protocol.Message id _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Partial id _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Delta id _ _ _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Tool id _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Tasks id _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Queue id _ ->
            ( applyEvent id event model, Cmd.none )

        Protocol.Notice id level noticeText ->
            let
                updated =
                    applyEvent id event model
            in
            if isCurrent id model then
                ( setNotice level noticeText updated, Cmd.none )

            else
                ( model, Cmd.none )

        Protocol.Removed id ->
            removedEvent id model

        Protocol.Sequenced _ inner ->
            dispatchServerEvent inner model

        Protocol.Ignored ->
            ( model, Cmd.none )


eventSessionId : Protocol.ServerEvent -> Maybe String
eventSessionId event =
    case event of
        Protocol.Meta id _ ->
            Just id

        Protocol.Message id _ ->
            Just id

        Protocol.Partial id _ ->
            Just id

        Protocol.Delta id _ _ _ ->
            Just id

        Protocol.Tool id _ ->
            Just id

        Protocol.Tasks id _ ->
            Just id

        Protocol.Queue id _ ->
            Just id

        Protocol.Notice id _ _ ->
            Just id

        Protocol.Removed id ->
            Just id

        Protocol.Sequenced _ inner ->
            eventSessionId inner

        Protocol.Sessions _ ->
            Nothing

        Protocol.Ignored ->
            Nothing


isBufferable : Protocol.ServerEvent -> Bool
isBufferable event =
    case event of
        Protocol.Sessions _ ->
            False

        Protocol.Ignored ->
            False

        Protocol.Sequenced _ inner ->
            isBufferable inner

        _ ->
            True


advanceSeq : Maybe Int -> Maybe String -> Model -> Model
advanceSeq maybeSeq sessionId model =
    case ( maybeSeq, sessionId, model.current ) of
        ( Just seq, Just targetId, Just session ) ->
            if Session.id session == targetId then
                { model | lastSeq = max model.lastSeq seq }

            else
                model

        _ ->
            model


capBuffer : List BufferedEvent -> List BufferedEvent
capBuffer buffered =
    if List.length buffered > 1000 then
        List.drop (List.length buffered - 1000) buffered

    else
        buffered


applyEvent : String -> Protocol.ServerEvent -> Model -> Model
applyEvent id event model =
    case model.current of
        Just session ->
            if Session.id session == id then
                { model | current = Just (Session.apply event session) }

            else
                model

        Nothing ->
            model


isCurrent : String -> Model -> Bool
isCurrent id model =
    case model.current of
        Just session ->
            Session.id session == id

        Nothing ->
            False


metaEvent : String -> SessionMeta -> Model -> ( Model, Cmd Msg )
metaEvent id meta model =
    let
        current =
            case model.current of
                Just session ->
                    if Session.id session == id then
                        let
                            applied =
                                Session.apply (Protocol.Meta id meta) session
                        in
                        Just (Session.setMeta meta applied)

                    else
                        Just session

                Nothing ->
                    Nothing

        notice =
            if isCurrent id model && isUnavailable meta.status then
                Just
                    { level = Protocol.NoticeWarning
                    , text = sessionName meta ++ " is offline; snapshot retained."
                    }

            else
                model.notice
    in
    let
        ( ensured, ensureCmd ) =
            ensureSelection { model | sessions = upsertMeta meta model.sessions, current = current, notice = notice }

        ( selected, selectCmd ) =
            selectPendingChat ensured

        urlCmd =
            case selected.current of
                Just session ->
                    if Session.id session == id then
                        urlForSession selected meta

                    else
                        Cmd.none

                Nothing ->
                    Cmd.none
    in
    ( selected, Cmd.batch [ ensureCmd, selectCmd, urlCmd ] )


sessionsEvent : List SessionMeta -> Model -> ( Model, Cmd Msg )
sessionsEvent metas model =
    let
        current =
            case model.current of
                Just session ->
                    let
                        id =
                            Session.id session

                        applied =
                            Session.apply (Protocol.Sessions metas) session
                    in
                    case findMeta id metas of
                        Just meta ->
                            Just (Session.setMeta meta applied)

                        Nothing ->
                            let
                                meta =
                                    Session.meta applied
                            in
                            Just (Session.setMeta { meta | status = Offline } applied)

                Nothing ->
                    Nothing
    in
    let
        ( ensured, ensureCmd ) =
            ensureSelection { model | sessions = metas, current = current, notice = sessionsNotice metas model }

        ( selected, selectCmd ) =
            selectPendingChat ensured
    in
    ( selected, Cmd.batch [ ensureCmd, selectCmd ] )


sessionsNotice : List SessionMeta -> Model -> Maybe Notice
sessionsNotice metas model =
    case model.current of
        Nothing ->
            model.notice

        Just session ->
            let
                snapshotMeta =
                    Session.meta session

                id =
                    Session.id session
            in
            case findMeta id metas of
                Nothing ->
                    Just
                        { level = Protocol.NoticeWarning
                        , text = sessionName snapshotMeta ++ " was removed; snapshot retained."
                        }

                Just meta ->
                    if isUnavailable meta.status then
                        Just
                            { level = Protocol.NoticeWarning
                            , text = sessionName meta ++ " is offline; snapshot retained."
                            }

                    else
                        model.notice


removedEvent : String -> Model -> ( Model, Cmd Msg )
removedEvent id model =
    let
        current =
            case model.current of
                Just session ->
                    if Session.id session == id then
                        let
                            applied =
                                Session.apply (Protocol.Removed id) session

                            meta =
                                Session.meta applied
                        in
                        Just (Session.setMeta { meta | status = Offline } applied)

                    else
                        Just session

                Nothing ->
                    Nothing

        notice =
            if isCurrent id model then
                case model.current of
                    Just session ->
                        Just
                            { level = Protocol.NoticeWarning
                            , text = sessionName (Session.meta session) ++ " was removed; snapshot retained."
                            }

                    Nothing ->
                        model.notice

            else
                model.notice
    in
    ensureSelection
        { model
            | sessions = removeMeta id model.sessions
            , current = current
            , notice = notice
        }


snapshotLoaded : String -> Protocol.Snapshot -> Model -> ( Model, Cmd Msg )
snapshotLoaded id snapshot model =
    if model.loadingSession == Just id then
        let
            session =
                Session.fromSnapshot snapshot

            meta =
                Session.meta session

            buffered =
                replayEvents id snapshot.seq model.eventBuffer

            base =
                { model
                    | current = Just session
                    , sessions = upsertMeta meta model.sessions
                    , loadingSession = Nothing
                    , preferredSession = Nothing
                    , failedSessions = List.filter (\failedId -> failedId /= id) model.failedSessions
                    , notice = Nothing
                    , eventBuffer = []
                    , lastSeq = snapshot.seq
                  }

            replayed =
                List.foldl
                    (\entry currentModel ->
                        Tuple.first (handleSequenced entry.seq entry.event currentModel)
                    )
                    base
                    buffered
            urlCmd =
                case replayed.current of
                    Just current ->
                        urlForSession replayed (Session.meta current)

                    Nothing ->
                        Cmd.none
        in
        ( replayed, urlCmd )

    else
        ( model, Cmd.none )


replayEvents : String -> Int -> List BufferedEvent -> List BufferedEvent
replayEvents id snapshotSeq buffered =
    buffered
        |> List.filter
            (\entry ->
                entry.sessionId
                    == Just id
                    && (case entry.seq of
                            Just seq ->
                                seq > snapshotSeq

                            Nothing ->
                                True
                       )
            )
        |> List.sortWith
            (\left right ->
                compare (entrySeqKey left) (entrySeqKey right)
            )


entrySeqKey : BufferedEvent -> Int
entrySeqKey entry =
    Maybe.withDefault -1 entry.seq


snapshotFailed : String -> String -> Model -> ( Model, Cmd Msg )
snapshotFailed id err model =
    if model.loadingSession == Just id then
        let
            failedSessions =
                if List.member id model.failedSessions then
                    model.failedSessions

                else
                    id :: model.failedSessions

            updated =
                { model
                    | loadingSession = Nothing
                    , preferredSession = Nothing
                    , failedSessions = failedSessions
                    , eventBuffer = []
                    , lastSeq = 0
                    , notice =
                        Just
                            { level = Protocol.NoticeError
                            , text = "Could not load session: " ++ err
                            }
                }
        in
        ensureSelection updated

    else
        ( model, Cmd.none )


setNotice : Protocol.NoticeLevel -> String -> Model -> Model
setNotice level noticeText model =
    { model | notice = Just { level = level, text = noticeText } }


findMeta : String -> List SessionMeta -> Maybe SessionMeta
findMeta id metas =
    metas
        |> List.filter (\meta -> meta.id == id)
        |> List.head


upsertMeta : SessionMeta -> List SessionMeta -> List SessionMeta
upsertMeta meta metas =
    if List.any (\item -> item.id == meta.id) metas then
        List.map (\item -> if item.id == meta.id then meta else item) metas

    else
        meta :: metas


removeMeta : String -> List SessionMeta -> List SessionMeta
removeMeta id metas =
    List.filter (\meta -> meta.id /= id) metas


currentMeta : Model -> Maybe SessionMeta
currentMeta model =
    case model.current of
        Just session ->
            Just (Session.meta session)

        Nothing ->
            Nothing


currentTasks : Model -> List Protocol.Task
currentTasks model =
    case model.current of
        Just session ->
            Session.tasks session

        Nothing ->
            []


taskButtonLabel : Model -> String
taskButtonLabel model =
    let
        count =
            List.length (currentTasks model)
    in
    if count > 0 then
        "Tasks (" ++ String.fromInt count ++ ")"

    else
        "Tasks"


{-| Render the application shell. -}
view : Model -> Html Msg
view model =
    if Auth.isSignedOut model.auth then
        Html.map AuthMsg (Auth.view model.auth)

    else
        viewApp model


viewApp : Model -> Html Msg
viewApp model =
    div [ class "app" ]
        [ viewHeader model
        , viewNotice model.notice
        , div [ class "workspace" ]
            [ viewDrawer model
            , Html.map TasksMsg (Tasks.view model.taskDrawer (currentTasks model))
            , main_ [ class "main" ]
                [ viewBreadcrumb model
                , case model.current of
                    Just session ->
                        lazy5 viewTranscript model.thinkingExpanded model.toolsExpanded model.approvals session model.files

                    Nothing ->
                        viewEmpty model
                ]
            ]
        , viewPendingBar model
        , viewComposer model
        , Html.map FilesMsg (lazy Files.viewer model.files)
        ]


viewTranscript : Bool -> Bool -> Approvals.Model -> Session.Session -> Files.Model -> Html Msg
viewTranscript thinkingExpanded toolsExpanded approvals session files =
    let
        records =
            Session.messages session
                |> List.filterMap
                    (\message ->
                        case message of
                            Protocol.ApprovalRecordMessage record ->
                                Just record

                            _ ->
                                Nothing
                    )

        feed =
            Approvals.feed approvals (Session.id session) records
    in
    Transcript.view thinkingExpanded
        toolsExpanded
        { record = feed.record
        , unrecorded = feed.unrecorded
        }
        files
        session
        |> Html.map transcriptMsg


transcriptMsg : Transcript.Msg -> Msg
transcriptMsg msg =
    case msg of
        Transcript.ApprovalMsg approvalsMsg ->
            ApprovalsMsg approvalsMsg

        Transcript.FileMsg filesMsg ->
            FilesMsg filesMsg


{-| Points at pending prompts the reader cannot see: one in this feed but
scrolled away (the shell's script reveals the jump only then), or one in
another session.
-}
viewPendingBar : Model -> Html Msg
viewPendingBar model =
    let
        currentId =
            Maybe.map Session.id model.current

        here =
            currentId |> Maybe.andThen (Approvals.firstPendingIn model.approvals)

        elsewhere =
            Approvals.pendingSessions model.approvals
                |> List.filter (\sessionId -> Just sessionId /= currentId)

        nameOf sessionId =
            findMeta sessionId model.sessions
                |> Maybe.map sessionName
                |> Maybe.withDefault sessionId
    in
    if here == Nothing && List.isEmpty elsewhere then
        text ""

    else
        div [ class "approval-pending-bar", attribute "aria-label" "Pending approvals" ]
            (List.filterMap identity
                [ Maybe.map
                    (\cardId ->
                        button
                            [ class "button approval-jump"
                            , attribute "type" "button"
                            , onClick (JumpTo cardId)
                            ]
                            [ text "Pending approval" ]
                    )
                    here
                ]
                ++ List.map
                    (\sessionId ->
                        button
                            [ class "button approval-elsewhere"
                            , attribute "type" "button"
                            , onClick (SelectSession sessionId)
                            ]
                            [ text ("Approval pending in " ++ truncate 32 (nameOf sessionId) ++ " →") ]
                    )
                    (List.take 2 elsewhere)
                ++ (if List.length elsewhere > 2 then
                        [ span [ class "approval-elsewhere-more" ] [ text ("+" ++ String.fromInt (List.length elsewhere - 2) ++ " more") ] ]

                    else
                        []
                   )
            )


viewHeader : Model -> Html Msg
viewHeader model =
    header [ class "app-header", id "app-header" ]
        [ button
            [ class "brand brand-sessions glass-island phone-hamburger"
            , onClick ToggleDrawer
            , attribute "aria-expanded" (boolAttribute model.drawerOpen)
            , attribute "aria-controls" "sessions-drawer"
            , attribute "aria-label"
                (if model.drawerOpen then
                    "Close sessions menu"

                 else
                    "Open sessions menu"
                )
            , title "Sessions"
            ]
            ([ span [ class "brand-mark" ] [ text "pi" ]
             , span [ class "hamburger-icon", attribute "aria-hidden" "true" ] [ text "☰" ]
             , case currentMeta model of
                Just meta ->
                    span [ class "session-heading" ]
                        [ span [ class "session-name" ] [ text (sessionName meta) ]
                        , span [ class "session-cwd", title (Maybe.withDefault "" meta.cwd) ]
                            [ text (truncate 48 (Maybe.withDefault "" meta.cwd)) ]
                        ]

                Nothing ->
                    span [ class "session-heading" ]
                        [ span [ class "session-name" ] [ text "pi-webchat" ] ]
             ]
                ++ viewHamburgerBadge model
            )
        , phoneSessionPill model
        , case currentMeta model of
            Just meta ->
                viewSessionMeta meta

            Nothing ->
                text ""
        , nav [ class "header-actions" ] (headerButtons model)
        ]


phoneSessionPill : Model -> Html Msg
phoneSessionPill model =
    case currentMeta model of
        Just meta ->
            div [ class "phone-session-pill glass-island" ]
            (case meta.parentId of
                Just parentId ->
                    [ button
                        [ class "phone-parent-back"
                        , attribute "type" "button"
                        , onClick (SelectSession parentId)
                        , attribute "aria-label" "Back to parent session"
                        , title "Back to parent session"
                        ]
                        [ text "←" ]
                    , span [ class "phone-session-name" ] [ text (sessionName meta) ]
                    , phoneStatus model meta
                    ]

                Nothing ->
                    [ span [ class "phone-session-name" ] [ text (sessionName meta) ]
                    , phoneStatus model meta
                    ]
            )

        Nothing ->
            div [ class "phone-session-pill glass-island" ]
                [ span [ class "phone-session-name" ] [ text "pi-webchat" ] ]


{-| A pending approval outranks the run status and leads to its card.
-}
phoneStatus : Model -> SessionMeta -> Html Msg
phoneStatus model meta =
    case Approvals.firstPendingIn model.approvals meta.id of
        Just cardId ->
            button
                [ class "phone-approval"
                , attribute "type" "button"
                , onClick (JumpTo cardId)
                , attribute "aria-label" "Go to the pending approval"
                ]
                [ span [ class "phone-status-glyph", attribute "aria-hidden" "true" ] [ text "◆" ]
                , text "approval"
                ]

        Nothing ->
            span [ class ("phone-status status-" ++ statusClass meta.status), title (statusLabel meta.status) ]
                [ span [ class "phone-status-glyph", attribute "aria-hidden" "true" ] [ text (statusGlyph meta.status) ]
                , span [ class "phone-status-label" ] [ text (statusLabel meta.status) ]
                ]


statusGlyph : SessionStatus -> String
statusGlyph status =
    case status of
        Idle ->
            "○"

        Running ->
            "●"

        WaitingUi ->
            "◆"

        Offline ->
            "×"

        Ended ->
            "■"


viewBreadcrumb : Model -> Html Msg
viewBreadcrumb model =
    case currentMeta model of
        Just meta ->
            case meta.parentId of
                Just parentId ->
                    let
                        parentName =
                            case findMeta parentId model.sessions of
                                Just parent ->
                                    sessionName parent

                                Nothing ->
                                    parentId
                    in
                    nav [ class "session-breadcrumb", attribute "aria-label" "Session hierarchy" ]
                        [ button
                            [ class "button session-breadcrumb-parent"
                            , attribute "type" "button"
                            , onClick (SelectSession parentId)
                            , attribute "aria-label" "Back to parent session"
                            ]
                            [ text ("← " ++ parentName) ]
                        ]

                Nothing ->
                    text ""

        Nothing ->
            text ""


viewSessionMeta : SessionMeta -> Html Msg
viewSessionMeta meta =
    div [ class "session-meta" ]
        [ span [ class "meta-item model" ] [ text (Maybe.withDefault "No model" meta.model) ]
        , span [ class "meta-item thinking" ] [ text (Maybe.withDefault "Thinking default" meta.thinkingLevel) ]
        , case meta.agentStatus of
            Just agentStatus ->
                span [ class "meta-item agent-status" ]
                    [ text
                        ((Maybe.withDefault "agent" meta.agentType)
                            ++ " · "
                            ++ agentStatusLabel agentStatus
                        )
                    ]

            Nothing ->
                text ""
        , statusBadge meta.status
        , viewActivityIndicator meta
        , span [ class "meta-item usage" ]
            [ text
                ("Input "
                    ++ String.fromInt meta.usage.input
                    ++ " / Output "
                    ++ String.fromInt meta.usage.output
                    ++ " / Cost $"
                    ++ formatCost meta.usage.cost
                )
            ]
        , span [ class "meta-item context" ] [ text (contextLabel meta.contextPercent) ]
        ]


statusBadge : SessionStatus -> Html Msg
statusBadge status =
    span [ class ("status-badge status-" ++ statusClass status) ] [ text (statusLabel status) ]


viewActivityIndicator : SessionMeta -> Html Msg
viewActivityIndicator meta =
    if meta.status == Running || meta.compacting == True then
        span [ class "activity-indicator", attribute "aria-live" "polite", attribute "aria-label" "Agent is working" ]
            [ span [ class "activity-label" ]
                [ text (if meta.compacting == True then "Compacting…" else "Thinking…") ]
            , span [ class "activity-dots", attribute "aria-hidden" "true" ]
                [ span [] [], span [] [], span [] [] ]
            ]

    else
        text ""


headerButtons : Model -> List (Html Msg)
headerButtons model =
    let
        meta =
            currentMeta model

        capabilities =
            case meta of
                Just current ->
                    effectiveCapabilities current

                Nothing ->
                    noCapabilities

        running =
            case meta of
                Just current ->
                    current.status == Running

                Nothing ->
                    False

        actions =
            List.filterMap identity
                [ if capabilities.compact then
                    Just
                        (button
                            [ class "button"
                            , attribute "type" "button"
                            , onClick (ComposerMsg Composer.Compact)
                            ]
                            [ text "Compact" ]
                        )

                  else
                    Nothing
                , if capabilities.newSession then
                    Just
                        (button
                            [ class "button header-new glass-island"
                            , attribute "type" "button"
                            , onClick (ComposerMsg Composer.New)
                            , attribute "aria-label" "New session"
                            ]
                            [ text "New" ]
                        )

                  else
                    Nothing
                , if running && capabilities.abort then
                    Just
                        (button
                            [ class "button danger"
                            , attribute "type" "button"
                            , onClick (ComposerMsg Composer.Abort)
                            ]
                            [ text "Abort" ]
                        )

                  else
                    Nothing
                ]
    in
    [ button
        [ class "button"
        , attribute "type" "button"
        , onClick ToggleDrawer
        , attribute "aria-expanded" (boolAttribute model.drawerOpen)
        ]
        (text "Sessions" :: viewElsewhereBadge model)
    , button
        [ class "button"
        , attribute "type" "button"
        , onClick (TasksMsg Tasks.ToggleDrawer)
        , attribute "aria-expanded" (boolAttribute (Tasks.isOpen model.taskDrawer))
        , attribute "aria-controls" "tasks-drawer"
        ]
        [ text (taskButtonLabel model) ]
    , button
        [ class "button"
        , attribute "type" "button"
        , onClick ToggleThinking
        , attribute "aria-pressed" (boolAttribute model.thinkingExpanded)
        ]
        [ text (if model.thinkingExpanded then "Hide thinking" else "Show thinking") ]
    , button
        [ class "button"
        , attribute "type" "button"
        , onClick ToggleTools
        , attribute "aria-pressed" (boolAttribute model.toolsExpanded)
        ]
        [ text (if model.toolsExpanded then "Hide tool output" else "Show tool output") ]
    ]
        ++ actions
        ++ (if Auth.canSignOut model.auth then
                [ button
                    [ class "button sign-out"
                    , attribute "type" "button"
                    , onClick SignOut
                    ]
                    [ text "Sign out" ]
                ]

            else
                []
           )


viewHamburgerBadge : Model -> List (Html Msg)
viewHamburgerBadge model =
    let
        others =
            Approvals.pendingSessions model.approvals
                |> List.filter (\sessionId -> Just sessionId /= Maybe.map Session.id model.current)
                |> List.length
    in
    if others > 0 then
        [ span [ class "hamburger-approval-badge", title "Key approvals pending in other sessions" ] [ text (String.fromInt others) ] ]

    else
        []


viewElsewhereBadge : Model -> List (Html Msg)
viewElsewhereBadge model =
    let
        others =
            Approvals.pendingSessions model.approvals
                |> List.filter (\sessionId -> Just sessionId /= Maybe.map Session.id model.current)
                |> List.length
    in
    if others > 0 then
        [ span [ class "approval-badge", title "Key approvals pending in other sessions" ] [ text (String.fromInt others) ] ]

    else
        []


viewDrawer : Model -> Html Msg
viewDrawer model =
    let
        rows =
            sessionRows model.collapsedRoots model.sessions
    in
    div [ class "drawer-layer" ]
        [ if model.drawerOpen then
            button
                [ class "drawer-backdrop"
                , attribute "type" "button"
                , onClick ToggleDrawer
                , attribute "aria-label" "Close sessions"
                ]
                []

          else
            text ""
        , aside
            ([ classList [ ( "session-drawer", True ), ( "open", model.drawerOpen ) ]
             , id "sessions-drawer"
             , attribute "role" "dialog"
             , attribute "aria-modal" "true"
             , attribute "aria-label" "Sessions"
             , attribute "aria-hidden" (boolAttribute (not model.drawerOpen))
             ]
                ++ (if model.drawerOpen then
                        []

                    else
                        [ attribute "inert" "" ]
                   )
            )
            [ div [ class "drawer-header" ]
                [ span [ class "drawer-title" ] [ text "Sessions" ]
                , button
                    [ class "button drawer-close"
                    , attribute "type" "button"
                    , onClick ToggleDrawer
                    , attribute "aria-label" "Close sessions menu"
                    ]
                    [ text "Close" ]
                ]
            , if model.durable then
                button
                    [ class "button drawer-new-chat"
                    , attribute "type" "button"
                    , onClick NewChat
                    , disabled model.creatingChat
                    ]
                    [ text
                        (if model.creatingChat then
                            "Creating…"

                         else
                            "New chat"
                        )
                    ]

              else
                text ""
            , ul [ class "session-list" ]
                (List.map (sessionRow model) rows)
            , if List.isEmpty model.sessions then
                div [ class "drawer-empty" ] [ text "No sessions yet." ]

              else
                text ""
            , viewDrawerPhone model
            ]
        ]


viewDrawerPhone : Model -> Html Msg
viewDrawerPhone model =
    div [ class "drawer-phone-only" ]
        [ nav [ class "drawer-actions", attribute "aria-label" "Session actions" ] (drawerActions model)
        , case model.current of
            Just session ->
                let
                    meta =
                        Session.meta session
                in
                div [ class "drawer-session-details" ]
                    [ h2 [ class "drawer-section-title" ] [ text "Session details" ]
                    , detailRow "Working directory" (Maybe.withDefault "Not available" meta.cwd)
                    , Html.map ComposerMsg
                        (div [ class "drawer-session-settings" ]
                            (Composer.sessionSettings (composerConfig model session))
                        )
                    , detailRow "Tokens"
                        ("Input "
                            ++ String.fromInt meta.usage.input
                            ++ " · Output "
                            ++ String.fromInt meta.usage.output
                        )
                    , detailRow "Cost" ("$" ++ formatCost meta.usage.cost)
                    , detailRow "Context" (contextLabel meta.contextPercent)
                    ]

            Nothing ->
                text ""
        ]


drawerActions : Model -> List (Html Msg)
drawerActions model =
    let
        capabilities =
            currentMeta model
                |> Maybe.map effectiveCapabilities
                |> Maybe.withDefault noCapabilities
    in
    [ button
        [ class "button drawer-action"
        , attribute "type" "button"
        , onClick (TasksMsg Tasks.ToggleDrawer)
        , attribute "aria-expanded" (boolAttribute (Tasks.isOpen model.taskDrawer))
        , attribute "aria-controls" "tasks-drawer"
        ]
        [ text (taskButtonLabel model) ]
    , button
        [ class "button drawer-action"
        , attribute "type" "button"
        , onClick ToggleThinking
        , attribute "aria-pressed" (boolAttribute model.thinkingExpanded)
        ]
        [ text (if model.thinkingExpanded then "Hide thinking" else "Show thinking") ]
    , button
        [ class "button drawer-action"
        , attribute "type" "button"
        , onClick ToggleTools
        , attribute "aria-pressed" (boolAttribute model.toolsExpanded)
        ]
        [ text (if model.toolsExpanded then "Hide tool output" else "Show tool output") ]
    ]
        ++ (if capabilities.compact then
                [ button
                    [ class "button drawer-action"
                    , attribute "type" "button"
                    , onClick (ComposerMsg Composer.Compact)
                    ]
                    [ text "Compact" ]
                ]

            else
                []
           )
        ++ (if Auth.canSignOut model.auth then
                [ button
                    [ class "button drawer-action passkey-action"
                    , attribute "type" "button"
                    , onClick PasskeyRegister
                    ]
                    [ text "Add fingerprint" ]
                , button
                    [ class "button drawer-action drawer-sign-out"
                    , attribute "type" "button"
                    , onClick SignOut
                    ]
                    [ text "Sign out" ]
                ]

            else
                []
           )


detailRow : String -> String -> Html Msg
detailRow label value =
    div [ class "drawer-detail-row" ]
        [ span [ class "drawer-detail-label" ] [ text label ]
        , span [ class "drawer-detail-value" ] [ text value ]
        ]


sessionRows : List String -> List SessionMeta -> List ( SessionMeta, Int, Bool )
sessionRows collapsed sessions =
    let
        roots =
            sessions
                |> List.filter (\meta -> not (hasKnownParent meta sessions))
                |> sortSessions
    in
    collectSessionRows collapsed sessions [] 0 roots


hasKnownParent : SessionMeta -> List SessionMeta -> Bool
hasKnownParent meta sessions =
    case meta.parentId of
        Just parentId ->
            List.any (\candidate -> candidate.id == parentId) sessions

        Nothing ->
            False


childrenOf : String -> List SessionMeta -> List SessionMeta
childrenOf parentId sessions =
    sessions
        |> List.filter (\meta -> meta.parentId == Just parentId)
        |> sortSessions


collectSessionRows : List String -> List SessionMeta -> List String -> Int -> List SessionMeta -> List ( SessionMeta, Int, Bool )
collectSessionRows collapsed sessions visited depth metas =
    List.concatMap
        (\meta ->
            let
                children =
                    childrenOf meta.id sessions
                        |> List.filter (\child -> not (List.member child.id visited))

                hasChildren =
                    not (List.isEmpty children)

                row =
                    ( meta, depth, hasChildren )

                nextVisited =
                    meta.id :: visited
            in
            if hasChildren && not (List.member meta.id collapsed) then
                row :: collectSessionRows collapsed sessions nextVisited (depth + 1) children

            else
                [ row ]
        )
        metas


sortSessions : List SessionMeta -> List SessionMeta
sortSessions metas =
    List.sortWith compareSessions metas


compareSessions : SessionMeta -> SessionMeta -> Order
compareSessions left right =
    case compareMaybeFloat left.order right.order of
        EQ ->
            case compareMaybeFloat left.startedAt right.startedAt of
                EQ ->
                    case compareMaybeFloat left.createdAt right.createdAt of
                        EQ ->
                            compare left.id right.id

                        other ->
                            other

                other ->
                    other

        other ->
            other


compareMaybeFloat : Maybe Float -> Maybe Float -> Order
compareMaybeFloat left right =
    case ( left, right ) of
        ( Just a, Just b ) ->
            compare a b

        ( Just _, Nothing ) ->
            LT

        ( Nothing, Just _ ) ->
            GT

        ( Nothing, Nothing ) ->
            EQ


sessionRow : Model -> ( SessionMeta, Int, Bool ) -> Html Msg
sessionRow model ( meta, depth, hasChildren ) =
    let
        pending =
            Approvals.pendingIn model.approvals meta.id

        selected =
            case model.current of
                Just session ->
                    Session.id session == meta.id

                Nothing ->
                    False

        isChild =
            depth > 0

        isCollapsed =
            List.member meta.id model.collapsedRoots

        capabilities =
            effectiveCapabilities meta
    in
    li
        [ classList
            [ ( "session-list-item", True )
            , ( "session-child-item", isChild )
            ]
        ]
        [ div [ class "session-row" ]
            [ if hasChildren then
                button
                    [ class "session-collapse"
                    , attribute "type" "button"
                    , onClick (ToggleRoot meta.id)
                    , attribute "aria-expanded" (boolAttribute (not isCollapsed))
                    , attribute "aria-label"
                        (if isCollapsed then
                            "Expand " ++ sessionName meta

                         else
                            "Collapse " ++ sessionName meta
                        )
                    ]
                    [ text
                        (if isCollapsed then
                            "▸"

                         else
                            "▾"
                        )
                    ]

              else
                span [ class "session-collapse-spacer" ] []
            , button
                [ classList
                    [ ( "session-item", True )
                    , ( "selected", selected )
                    , ( "session-child", isChild )
                    ]
                , attribute "type" "button"
                , style "margin-left" (String.fromInt (depth * 16) ++ "px")
                , onClick (SelectSession meta.id)
                ]
                [ div [ class "session-item-top" ]
                    [ span [ class ("status-dot status-" ++ statusClass meta.status) ] []
                    , span [ class "session-item-name" ] [ text (sessionName meta) ]
                    , if pending > 0 then
                        span
                            [ class "session-item-approvals"
                            , title (String.fromInt pending ++ " pending key approval" ++ (if pending == 1 then "" else "s"))
                            ]
                            [ text ("🔑 " ++ String.fromInt pending) ]

                      else
                        text ""
                    , span [ class "session-item-status" ] [ text (rowStatusLabel meta) ]
                    ]
                , viewAgentLine meta
                , div [ class "session-item-cwd" ]
                    [ text (truncate 36 (Maybe.withDefault "" meta.cwd)) ]
                , div [ class "session-item-model" ]
                    [ text (Maybe.withDefault "No model" meta.model) ]
                ]
            ]
        , if capabilities.rename || capabilities.delete then
            sessionActions meta capabilities

          else
            text ""
        , case model.renaming of
            Just state ->
                if state.sessionId == meta.id then
                    renameForm state

                else
                    text ""

            Nothing ->
                text ""
        , case model.confirmDelete of
            Just deleteId ->
                if deleteId == meta.id then
                    deleteConfirmation model meta

                else
                    text ""

            Nothing ->
                text ""
        ]


sessionActions : SessionMeta -> Protocol.SessionCapabilities -> Html Msg
sessionActions meta capabilities =
    div [ class "session-item-actions" ]
        (List.filterMap identity
            [ if capabilities.rename then
                Just
                    (button
                        [ class "button session-action session-rename"
                        , attribute "type" "button"
                        , attribute "aria-label" ("Rename " ++ sessionName meta)
                        , onClick (StartRename meta.id)
                        ]
                        [ text "Rename" ]
                    )

              else
                Nothing
            , if capabilities.delete then
                Just
                    (button
                        [ class "button session-action session-delete"
                        , attribute "type" "button"
                        , attribute "aria-label" ("Delete " ++ sessionName meta)
                        , onClick (RequestDelete meta.id)
                        ]
                        [ text "Delete" ]
                    )

              else
                Nothing
            ]
        )


renameForm : RenameState -> Html Msg
renameForm state =
    let
        inputId =
            "rename-chat-" ++ state.sessionId
    in
    div [ class "session-rename" ]
        [ label [ class "session-rename-label", for inputId ] [ text "Chat name" ]
        , input
            [ id inputId
            , class "session-rename-input"
            , attribute "type" "text"
            , value state.draft
            , disabled state.busy
            , onInput RenameDraftChanged
            ]
            []
        , div [ class "session-rename-actions" ]
            [ button
                [ class "button primary session-rename-save"
                , attribute "type" "button"
                , disabled (state.busy || String.isEmpty (String.trim state.draft))
                , onClick SubmitRename
                ]
                [ text
                    (if state.busy then
                        "Saving…"

                     else
                        "Save"
                    )
                ]
            , button
                [ class "button session-rename-cancel"
                , attribute "type" "button"
                , disabled state.busy
                , onClick CancelRename
                ]
                [ text "Cancel" ]
            ]
        ]


deleteConfirmation : Model -> SessionMeta -> Html Msg
deleteConfirmation model meta =
    let
        name =
            sessionName meta

        busy =
            model.deleting == Just meta.id
    in
    div
        [ class "session-confirm"
        , attribute "role" "alertdialog"
        , attribute "aria-label" ("Delete " ++ name)
        ]
        [ span [ class "session-confirm-text" ]
            [ text ("Delete " ++ name ++ "? This cannot be undone.") ]
        , div [ class "session-confirm-actions" ]
            [ button
                [ class "button danger session-confirm-delete"
                , attribute "type" "button"
                , disabled busy
                , onClick (ConfirmDelete meta.id)
                ]
                [ text
                    (if busy then
                        "Deleting…"

                     else
                        "Delete"
                    )
                ]
            , button
                [ class "button session-confirm-cancel"
                , attribute "type" "button"
                , disabled busy
                , onClick CancelDelete
                ]
                [ text "Cancel" ]
            ]
        ]


viewAgentLine : SessionMeta -> Html Msg
viewAgentLine meta =
    case ( meta.agentType, meta.agentDescription ) of
        ( Just agentType, Just description ) ->
            div [ class "session-item-agent" ] [ text (agentType ++ " · " ++ description) ]

        ( Just agentType, Nothing ) ->
            div [ class "session-item-agent" ] [ text agentType ]

        ( Nothing, Just description ) ->
            div [ class "session-item-agent" ] [ text description ]

        ( Nothing, Nothing ) ->
            text ""


rowStatusLabel : SessionMeta -> String
rowStatusLabel meta =
    case meta.agentStatus of
        Just agentStatus ->
            agentStatusLabel agentStatus

        Nothing ->
            statusLabel meta.status


agentStatusLabel : Protocol.AgentStatus -> String
agentStatusLabel status =
    case status of
        Protocol.AgentQueued ->
            "queued"

        Protocol.AgentRunning ->
            "running"

        Protocol.AgentCompleted ->
            "completed"

        Protocol.AgentFailed ->
            "failed"

        Protocol.AgentAborted ->
            "aborted"

        Protocol.AgentStopped ->
            "stopped"

        Protocol.AgentEnded ->
            "ended"


viewNotice : Maybe Notice -> Html Msg
viewNotice maybeNotice =
    case maybeNotice of
        Nothing ->
            div [ class "notice-slot" ] []

        Just notice ->
            div
                [ class ("notice-bar notice-" ++ noticeClass notice.level)
                , attribute "role" "alert"
                ]
                [ span [ class "notice-text" ] [ text notice.text ]
                , button [ class "button notice-dismiss", onClick DismissNotice ] [ text "Dismiss" ]
                ]


viewEmpty : Model -> Html Msg
viewEmpty model =
    let
        loading =
            case model.loadingSession of
                Just _ ->
                    True

                Nothing ->
                    False
    in
    div [ class "empty-state" ]
        [ div [ class "empty-title" ]
            [ text (if loading then "Loading session…" else "No session selected") ]
        , div [ class "empty-help" ] [ text "Open Sessions to choose a session." ]
        , div [ class "messages" ] (List.map (Html.map ApprovalsMsg) (Approvals.unlinked model.approvals))
        ]


viewComposer : Model -> Html Msg
viewComposer model =
    case model.current of
        Just session ->
            Html.map ComposerMsg
                (Composer.view (composerConfig model session))

        Nothing ->
            div [ class "composer composer-disabled" ]
                [ div [ class "composer-inner" ] [ text "Select a session to compose a prompt." ] ]


composerConfig : Model -> Session.Session -> Composer.Config
composerConfig model session =
    let
        meta =
            Session.meta session
    in
    { composer = model.composer
    , status = meta.status
    , models = meta.models
    , model = meta.model
    , thinkingLevels = meta.thinkingLevels
    , thinkingLevel = meta.thinkingLevel
    , research = meta.research
    , capabilities = effectiveCapabilities meta
    , queue = Session.queue session
    }


sessionName : SessionMeta -> String
sessionName meta =
    case meta.name of
        Just name ->
            if String.isEmpty name then
                meta.id

            else
                name

        Nothing ->
            meta.id


statusClass : SessionStatus -> String
statusClass status =
    case status of
        Idle ->
            "idle"

        Running ->
            "running"

        WaitingUi ->
            "waiting-ui"

        Offline ->
            "offline"

        Ended ->
            "ended"


statusLabel : SessionStatus -> String
statusLabel status =
    case status of
        Idle ->
            "idle"

        Running ->
            "running"

        WaitingUi ->
            "waiting UI"

        Offline ->
            "offline"

        Ended ->
            "ended"


noticeClass : Protocol.NoticeLevel -> String
noticeClass level =
    case level of
        Protocol.NoticeInfo ->
            "info"

        Protocol.NoticeWarning ->
            "warning"

        Protocol.NoticeError ->
            "error"


boolAttribute : Bool -> String
boolAttribute value =
    if value then
        "true"

    else
        "false"


contextLabel : Maybe Float -> String
contextLabel maybePercent =
    case maybePercent of
        Just percent ->
            String.fromFloat percent ++ "%"

        Nothing ->
            "Context n/a"


formatCost : Float -> String
formatCost cost =
    String.fromFloat (toFloat (round (cost * 100)) / 100)


truncate : Int -> String -> String
truncate limit value =
    if String.length value > limit then
        String.left (limit - 3) value ++ "..."

    else
        value
