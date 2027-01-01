module PiWebchat.Auth exposing
    ( Auth, Msg(..)
    , init, update, streamOpened, required
    , token, headers, isSignedIn, isSignedOut, canSignOut
    , view, logoutRequest
    )

{-| Password sign-in: the daemon trades the password for an opaque bearer
token, which every API request carries. Without a password configured the
daemon serves everyone, and the stream opening is what says so.

# State

@docs Auth, Msg, init, update, streamOpened, required

# Read

@docs token, headers, isSignedIn, isSignedOut, canSignOut

# Effects

@docs view, logoutRequest

-}

import Dict
import Html exposing (Html, button, div, form, h1, input, label, p, text)
import Html.Attributes exposing (attribute, autofocus, class, disabled, for, id, type_, value)
import Html.Events exposing (onClick, onInput, onSubmit)
import Http
import Json.Decode as Decode
import Json.Encode as Encode


{-| Whether this page may use the API, and with which token.
-}
type Auth
    = Checking
    | SignedIn (Maybe String)
    | SignedOut Form


type alias Form =
    { password : String
    , error : Maybe String
    , busy : Bool
    }


{-| Login form input and the daemon's answer.
-}
type Msg
    = PasswordChanged String
    | Submit
    | PasskeyLogin
    | PasskeyFailed String
    | LoggedIn (Result String String)


{-| A stored token is trusted until the daemon refuses it.
-}
init : Maybe String -> Auth
init stored =
    case stored of
        Just bearer ->
            SignedIn (Just bearer)

        Nothing ->
            Checking


{-| Reduce a form message; the third value is a token just issued.
-}
update : Msg -> Auth -> ( Auth, Cmd Msg, Maybe String )
update msg auth =
    case ( msg, auth ) of
        ( PasswordChanged password, SignedOut current ) ->
            ( SignedOut { current | password = password }, Cmd.none, Nothing )

        ( Submit, SignedOut current ) ->
            if current.busy || String.isEmpty current.password then
                ( auth, Cmd.none, Nothing )

            else
                ( SignedOut { current | busy = True, error = Nothing }, loginRequest current.password, Nothing )

        ( LoggedIn (Ok issued), SignedOut _ ) ->
            ( SignedIn (Just issued), Cmd.none, Just issued )

        ( LoggedIn (Err err), SignedOut current ) ->
            ( SignedOut { current | busy = False, error = Just err, password = "" }, Cmd.none, Nothing )

        ( PasskeyFailed err, SignedOut current ) ->
            ( SignedOut { current | busy = False, error = Just err }, Cmd.none, Nothing )

        _ ->
            ( auth, Cmd.none, Nothing )


{-| The stream opened without a token: the daemon has no password.
-}
streamOpened : Auth -> Auth
streamOpened auth =
    case auth of
        Checking ->
            SignedIn Nothing

        _ ->
            auth


{-| The daemon refused this page; a token it held has expired.
-}
required : Auth -> Auth
required auth =
    case auth of
        SignedOut _ ->
            auth

        SignedIn (Just _) ->
            SignedOut { password = "", busy = False, error = Just "Your session expired. Sign in again." }

        _ ->
            SignedOut { password = "", busy = False, error = Nothing }


{-| The bearer token, when there is one.
-}
token : Auth -> Maybe String
token auth =
    case auth of
        SignedIn bearer ->
            bearer

        _ ->
            Nothing


{-| Headers for an API request.
-}
headers : Auth -> List Http.Header
headers auth =
    case token auth of
        Just bearer ->
            [ Http.header "Authorization" ("Bearer " ++ bearer) ]

        Nothing ->
            []


{-| Whether the page has a usable session, with or without a token.
-}
isSignedIn : Auth -> Bool
isSignedIn auth =
    case auth of
        SignedIn _ ->
            True

        _ ->
            False


{-| The login form replaces the application.
-}
isSignedOut : Auth -> Bool
isSignedOut auth =
    case auth of
        SignedOut _ ->
            True

        _ ->
            False


{-| Only a token can be signed out.
-}
canSignOut : Auth -> Bool
canSignOut auth =
    token auth /= Nothing


{-| Ends the session on the daemon; the page forgets it either way.
-}
logoutRequest : Auth -> msg -> Cmd msg
logoutRequest auth done =
    case token auth of
        Just _ ->
            Http.request
                { method = "POST"
                , headers = headers auth
                , url = "/api/logout"
                , body = Http.emptyBody
                , expect = Http.expectWhatever (\_ -> done)
                , timeout = Nothing
                , tracker = Nothing
                }

        Nothing ->
            Cmd.none


loginRequest : String -> Cmd Msg
loginRequest password =
    Http.post
        { url = "/api/login"
        , body = Http.jsonBody (Encode.object [ ( "password", Encode.string password ) ])
        , expect = Http.expectStringResponse LoggedIn loginResult
        }


loginResult : Http.Response String -> Result String String
loginResult response =
    case response of
        Http.GoodStatus_ _ body ->
            Decode.decodeString (Decode.field "token" Decode.string) body
                |> Result.mapError (\_ -> "The server sent an unexpected answer.")

        Http.BadStatus_ metadata _ ->
            case metadata.statusCode of
                401 ->
                    Err "Wrong password."

                429 ->
                    Err
                        (case Maybe.andThen String.toInt (header "retry-after" metadata) of
                            Just seconds ->
                                "Too many attempts. Try again in " ++ String.fromInt seconds ++ " s."

                            Nothing ->
                                "Too many attempts. Try again shortly."
                        )

                code ->
                    Err ("Sign-in failed (HTTP " ++ String.fromInt code ++ ").")

        Http.BadUrl_ url ->
            Err ("Invalid login URL: " ++ url)

        Http.Timeout_ ->
            Err "Sign-in timed out."

        Http.NetworkError_ ->
            Err "Could not reach the server."


header : String -> Http.Metadata -> Maybe String
header name metadata =
    metadata.headers
        |> Dict.toList
        |> List.filter (\( key, _ ) -> String.toLower key == name)
        |> List.head
        |> Maybe.map Tuple.second


{-| The sign-in page.
-}
view : Auth -> Html Msg
view auth =
    case auth of
        SignedOut current ->
            div [ class "login" ]
                [ form [ class "login-card", onSubmit Submit ]
                    [ h1 [ class "login-title" ] [ text "pi-webchat" ]
                    , label [ class "login-label", for "login-password" ] [ text "Password" ]
                    , input
                        [ id "login-password"
                        , class "login-input"
                        , type_ "password"
                        , attribute "autocomplete" "current-password"
                        , autofocus True
                        , value current.password
                        , onInput PasswordChanged
                        , disabled current.busy
                        ]
                        []
                    , case current.error of
                        Just err ->
                            p [ class "login-error", attribute "role" "alert" ] [ text err ]

                        Nothing ->
                            text ""
                    , button
                        [ class "button primary login-submit"
                        , type_ "submit"
                        , disabled (current.busy || String.isEmpty current.password)
                        ]
                        [ text
                            (if current.busy then
                                "Signing in…"

                             else
                                "Sign in"
                            )
                        ]
                    , button
                        [ class "button login-passkey"
                        , type_ "button"
                        , onClick PasskeyLogin
                        , disabled current.busy
                        ]
                        [ text "Unlock with fingerprint" ]
                    ]
                ]

        _ ->
            text ""
