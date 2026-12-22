port module Main exposing
    ( main
    , serverEvent
    , streamOpen
    )

{-| Elm entry point and server-event port.

# Application

@docs main, serverEvent, streamOpen

-}

import Browser
import Json.Decode as Decode
import PiWebchat.App as App


{-| Create the browser element. -}
main : Program App.Flags App.Model App.Msg
main =
    Browser.element
        { init = App.init
        , update = App.update
        , view = App.view
        , subscriptions =
            \model ->
                Sub.batch
                    [ App.subscriptions model
                    , serverEvent App.ServerEvent
                    , streamOpen (\_ -> App.StreamOpened)
                    ]
        }


{-| Receive one decoded SSE payload from the HTML shell.
-}
port serverEvent : (Decode.Value -> msg) -> Sub msg


{-| Notify the application that the SSE stream opened or reconnected.
-}
port streamOpen : (String -> msg) -> Sub msg
