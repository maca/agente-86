port module Main exposing
    ( main
    , serverEvent
    , streamOpen
    , authRequired
    , fileEvent
    , overlayBack
    )

{-| Elm entry point and server-event port.

# Application

@docs main, serverEvent, streamOpen, authRequired

-}

import Browser
import Json.Decode as Decode
import PiWebchat.App as App
import PiWebchat.Files as Files
import PiWebchat.Ports as Ports


{-| Create the browser element. -}
main : Program App.Flags App.Model App.Msg
main =
    Browser.application
        { init = App.initWithUrl
        , update = App.update
        , view =
            \model ->
                { title = "pi-webchat"
                , body = [ App.view model ]
                }
        , subscriptions =
            \model ->
                Sub.batch
                    [ App.subscriptions model
                    , serverEvent App.ServerEvent
                    , streamOpen (\_ -> App.StreamOpened)
                    , authRequired (\_ -> App.AuthRequired)
                    , fileEvent (App.FilesMsg << Files.PortEvent)
                    , overlayBack App.OverlayBack
                    , Ports.passkeyResult App.PasskeyResult
                    ]
        , onUrlRequest = App.UrlRequested
        , onUrlChange = App.UrlChanged
        }


{-| Receive one decoded SSE payload from the HTML shell.
-}
port serverEvent : (Decode.Value -> msg) -> Sub msg


{-| Notify the application that the SSE stream opened or reconnected.
-}
port streamOpen : (String -> msg) -> Sub msg


{-| The daemon refused the stream: no token, or it expired.
-}
port authRequired : (String -> msg) -> Sub msg


{-| Receive progress, completed previews, and failures from the file shell.
-}
port fileEvent : (Decode.Value -> msg) -> Sub msg


{-| Close the overlay consumed by the shell's Back button or Escape key. -}
port overlayBack : (String -> msg) -> Sub msg
