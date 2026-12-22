module PiWebchat.Composer exposing
    ( Model
    , Config
    , Msg(..)
    , init
    , view
    )

{-| Prompt composition and run controls.

# State

@docs Model, Config, Msg, init

# View

@docs view

-}

import Html exposing (Html, button, div, label, option, select, span, text, textarea)
import Html.Attributes exposing (attribute, class, disabled, placeholder, selected, type_, value)
import Html.Events exposing (on, onClick, onInput, preventDefaultOn, targetValue)
import Json.Decode as Decode
import PiWebchat.Protocol exposing
    ( QueueItem
    , QueueItemStatus(..)
    , QueueMode(..)
    , SessionCapabilities
    , SessionStatus(..)
    )


{-| The editable draft.
-}
type alias Model =
    { draft : String
    }


{-| Everything the composer needs from the selected session.
-}
type alias Config =
    { composer : Model
    , status : SessionStatus
    , models : List String
    , model : Maybe String
    , thinkingLevels : List String
    , thinkingLevel : Maybe String
    , capabilities : SessionCapabilities
    , queue : List QueueItem
    }


{-| Composer events are mapped by the application into commands.
-}
type Msg
    = DraftChanged String
    | Prompt (Maybe String)
    | Abort
    | Compact
    | ClearQueue
    | New
    | ModelChanged String
    | ThinkingChanged String
    | NoOp


{-| Start with an empty draft. -}
init : Model
init =
    { draft = "" }


{-| Render a mobile-first prompt and session controls.
-}
view : Config -> Html Msg
view config =
    let
        capabilities =
            config.capabilities

        canSend =
            capabilities.prompt && String.trim config.composer.draft /= ""

        actions =
            (if capabilities.prompt then
                if config.status == Running then
                    runningActions config

                else
                    [ composerButton "button primary composer-send" "Send" (Prompt Nothing) (not canSend) ]

             else
                []
            )
                ++ queueActions config

        settings =
            List.filterMap identity
                [ if capabilities.model then
                    Just (modelSelect config)

                  else
                    Nothing
                , if capabilities.thinking then
                    Just (thinkingSelect config)

                  else
                    Nothing
                , if capabilities.compact then
                    Just (composerButton "button composer-compact" "Compact" Compact False)

                  else
                    Nothing
                , if capabilities.newSession then
                    Just (composerButton "button composer-new" "New" New False)

                  else
                    Nothing
                ]
    in
    div [ class "composer" ]
        [ div [ class "composer-inner" ]
            [ textarea
                [ class "composer-input"
                , value config.composer.draft
                , placeholder
                    (if capabilities.prompt then
                        "Ask pi…"

                     else
                        "Read-only session"
                    )
                , attribute "aria-label" "Prompt"
                , disabled (not capabilities.prompt)
                , onInput DraftChanged
                , preventDefaultOn "keydown" (keydownDecoder config)
                ]
                []
            , div [ class "composer-status" ]
                [ if config.status == Running && capabilities.prompt then
                    span [ class "composer-mode-hint" ]
                        [ text "Running: Steer delivers after the current tool batch; Follow-up waits for the run to settle. Enter queues a steer." ]

                  else
                    text ""
                , queueSummary config.queue
                ]
            , div [ class "composer-controls" ]
                [ div [ class "composer-actions" ] actions
                , div [ class "composer-settings" ] settings
                ]
            ]
        ]


composerButton : String -> String -> Msg -> Bool -> Html Msg
composerButton className labelText msg isDisabled =
    button
        [ class className
        , type_ "button"
        , onClick msg
        , disabled isDisabled
        ]
        [ text labelText ]


runningActions : Config -> List (Html Msg)
runningActions config =
    let
        canSend =
            String.trim config.composer.draft /= ""
    in
    List.filterMap identity
        [ if config.capabilities.steer then
            Just (composerButton "button composer-steer" "Steer" (Prompt (Just "steer")) (not (canSend && config.capabilities.prompt)))

          else
            Nothing
        , if config.capabilities.followUp then
            Just (composerButton "button composer-follow-up" "Follow-up" (Prompt (Just "followUp")) (not (canSend && config.capabilities.prompt)))

          else
            Nothing
        , if config.capabilities.abort then
            Just (composerButton "button danger composer-abort" "Abort" Abort False)

          else
            Nothing
        ]


queueActions : Config -> List (Html Msg)
queueActions config =
    if not (List.isEmpty config.queue) && (config.capabilities.steer || config.capabilities.followUp) then
        [ composerButton "button composer-clear" "Clear queued" ClearQueue False ]

    else
        []


isQueuePending : QueueItem -> Bool
isQueuePending item =
    item.status == QueueQueued


queueSummary : List QueueItem -> Html msg
queueSummary queueItems =
    let
        pending =
            List.filter isQueuePending queueItems

        steerCount =
            List.length (List.filter (\item -> item.mode == QueueSteer) pending)

        followUpCount =
            List.length (List.filter (\item -> item.mode == QueueFollowUp) pending)
    in
    if List.isEmpty pending then
        text ""

    else
        span [ class "composer-queue-summary" ]
            [ text
                ("Pending — Steer: "
                    ++ String.fromInt steerCount
                    ++ ", Follow-up: "
                    ++ String.fromInt followUpCount
                )
            ]


modelSelect : Config -> Html Msg
modelSelect config =
    label [ class "composer-field" ]
        [ span [ class "field-label" ] [ text "Model" ]
        , select
            [ class "select"
            , value (Maybe.withDefault "" config.model)
            , on "change" (Decode.map ModelChanged targetValue)
            , disabled False
            ]
            (selectOptions config.models config.model)
        ]


thinkingSelect : Config -> Html Msg
thinkingSelect config =
    label [ class "composer-field" ]
        [ span [ class "field-label" ] [ text "Thinking" ]
        , select
            [ class "select"
            , value (Maybe.withDefault "" config.thinkingLevel)
            , on "change" (Decode.map ThinkingChanged targetValue)
            , disabled False
            ]
            (selectOptions config.thinkingLevels config.thinkingLevel)
        ]


selectOptions : List String -> Maybe String -> List (Html Msg)
selectOptions values current =
    let
        allValues =
            case current of
                Just currentValue ->
                    if List.member currentValue values then
                        values

                    else
                        currentValue :: values

                Nothing ->
                    values
    in
    List.map
        (\item ->
            option
                [ value item
                , selected (Just item == current)
                ]
                [ text item ]
        )
        allValues


keydownDecoder : Config -> Decode.Decoder ( Msg, Bool )
keydownDecoder config =
    Decode.map2
        (\key shiftKey ->
            if key == "Enter" && not shiftKey then
                if config.status == Running && config.capabilities.prompt then
                    ( Prompt (Just (if config.capabilities.steer then "steer" else "followUp")), True )

                else
                    ( Prompt Nothing, True )

            else
                ( NoOp, False )
        )
        (Decode.field "key" Decode.string)
        (Decode.oneOf
            [ Decode.field "shiftKey" Decode.bool
            , Decode.succeed False
            ]
        )
