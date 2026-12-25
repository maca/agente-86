module AuthTest exposing (suite)

import Expect
import Html
import Html.Attributes
import PiWebchat.App as App
import PiWebchat.Auth as Auth
import Test exposing (Test, describe, test)
import Test.Html.Event as Event
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Sign-in"
        [ describe "auth state" stateTests
        , describe "application" appTests
        ]


stateTests : List Test
stateTests =
    [ test "a stored token is used as a bearer" <| \_ ->
        Auth.init (Just "tok")
            |> Expect.all
                [ Auth.token >> Expect.equal (Just "tok")
                , Auth.headers >> List.length >> Expect.equal 1
                , Auth.canSignOut >> Expect.equal True
                , Auth.isSignedOut >> Expect.equal False
                ]
    , test "a stream that opens without a token means no password is configured" <| \_ ->
        Auth.init Nothing
            |> Auth.streamOpened
            |> Expect.all
                [ Auth.isSignedOut >> Expect.equal False
                , Auth.canSignOut >> Expect.equal False
                , Auth.headers >> Expect.equal []
                ]
    , test "a login hands back the issued token" <| \_ ->
        let
            ( auth, _, issued ) =
                Auth.update (Auth.LoggedIn (Ok "new")) (Auth.required (Auth.init Nothing))
        in
        ( Auth.token auth, issued )
            |> Expect.equal ( Just "new", Just "new" )
    , test "a second refusal keeps the expiry message" <| \_ ->
        Auth.init (Just "tok")
            |> Auth.required
            |> Auth.required
            |> Auth.view
            |> Query.fromHtml
            |> Query.find [ Selector.class "login-error" ]
            |> Query.has [ Selector.text "expired" ]
    , test "an empty password is not submitted" <| \_ ->
        let
            ( auth, _, _ ) =
                Auth.update Auth.Submit (Auth.required (Auth.init Nothing))
        in
        Auth.view auth
            |> Query.fromHtml
            |> Query.find [ Selector.class "login-submit" ]
            |> Query.has [ Selector.disabled True ]
    , test "a refused login shows why and clears the field" <| \_ ->
        let
            ( typed, _, _ ) =
                Auth.update (Auth.PasswordChanged "nope") (Auth.required (Auth.init Nothing))

            ( refused, _, _ ) =
                Auth.update (Auth.LoggedIn (Err "Wrong password.")) typed
        in
        Auth.view refused
            |> Query.fromHtml
            |> Expect.all
                [ Query.find [ Selector.class "login-error" ] >> Query.has [ Selector.text "Wrong password." ]
                , Query.find [ Selector.class "login-input" ] >> Query.has [ Selector.attribute (valueAttribute "") ]
                ]
    ]


appTests : List Test
appTests =
    [ test "the daemon refusing a fresh page shows the login form and nothing else" <| \_ ->
        update App.AuthRequired (initial Nothing)
            |> App.view
            |> Query.fromHtml
            |> Expect.all
                [ Query.has [ Selector.id "login-password" ]
                , Query.hasNot [ Selector.class "app-header" ]
                , Query.hasNot [ Selector.class "login-error" ]
                ]
    , test "an expired token says so" <| \_ ->
        update App.SessionExpired (initial (Just "tok"))
            |> App.view
            |> Query.fromHtml
            |> Query.find [ Selector.class "login-error" ]
            |> Query.has [ Selector.text "expired" ]
    , test "signed in with a token, the header offers to sign out" <| \_ ->
        initial (Just "tok")
            |> App.view
            |> Query.fromHtml
            |> Query.find [ Selector.class "sign-out" ]
            |> Event.simulate Event.click
            |> Event.expect App.SignOut
    , test "without a password there is nothing to sign out of" <| \_ ->
        update App.StreamOpened (initial Nothing)
            |> App.view
            |> Query.fromHtml
            |> Query.hasNot [ Selector.class "sign-out" ]
    , test "signing out returns to the login form and forgets the token" <| \_ ->
        let
            model =
                update App.SignOut (initial (Just "tok"))
        in
        Expect.all
            [ \_ -> Auth.token model.auth |> Expect.equal Nothing
            , \_ -> model.sessions |> Expect.equal []
            , \_ -> App.view model |> Query.fromHtml |> Query.has [ Selector.id "login-password" ]
            , \_ -> App.view model |> Query.fromHtml |> Query.hasNot [ Selector.class "login-error" ]
            ]
            ()
    , test "a login takes the page back to the application" <| \_ ->
        update App.AuthRequired (initial Nothing)
            |> update (App.AuthMsg (Auth.LoggedIn (Ok "new")))
            |> Expect.all
                [ .auth >> Auth.token >> Expect.equal (Just "new")
                , App.view >> Query.fromHtml >> Query.has [ Selector.class "app-header" ]
                ]
    ]


initial : Maybe String -> App.Model
initial token =
    Tuple.first (App.init { sessionId = Nothing, token = token, pdfViewerEnabled = False })


update : App.Msg -> App.Model -> App.Model
update msg model =
    Tuple.first (App.update msg model)


valueAttribute : String -> Html.Attribute msg
valueAttribute =
    Html.Attributes.value
