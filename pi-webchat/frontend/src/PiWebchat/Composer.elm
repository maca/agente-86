module PiWebchat.Composer exposing
    ( Model
    , Config
    , Msg(..)
    , init
    , view
    , sessionSettings
    )

{-| Prompt composition and run controls.

# State

@docs Model, Config, Msg, init

# View

@docs view

-}

import Html exposing (Html, button, div, label, option, select, span, text, textarea)
import Html.Attributes exposing (attribute, class, classList, disabled, placeholder, rows, selected, type_, value)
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
    , research : Maybe Bool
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
    | ResearchToggled Bool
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
            sessionSettings config
                ++ List.filterMap identity
                    [ if capabilities.compact then
                        Just (composerButton "button composer-compact" "Compact" Compact False)

                      else
                        Nothing
                    , if capabilities.newSession then
                        Just (composerButton "button composer-new" "New" New False)

                      else
                        Nothing
                    ]
    in
    div
        [ classList
            [ ( "composer", True )
            , ( "has-draft", String.trim config.composer.draft /= "" )
            ]
        ]
        [ phoneQueue config
        , div [ class "composer-inner glass-island" ]
            [ if capabilities.research then
                div [ class "composer-input-row" ]
                    [ promptInput config
                    , researchToggle config
                    ]

              else
                promptInput config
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


promptInput : Config -> Html Msg
promptInput config =
    textarea
        [ class "composer-input"
        , rows 1
        , value config.composer.draft
        , placeholder
            (if config.capabilities.prompt then
                "Ask pi…"

             else
                "Read-only session"
            )
        , attribute "aria-label" "Prompt"
        , disabled (not config.capabilities.prompt)
        , onInput DraftChanged
        , preventDefaultOn "keydown" (keydownDecoder config)
        ]
        []


composerButton : String -> String -> Msg -> Bool -> Html Msg
composerButton className labelText msg isDisabled =
    button
        [ class className
        , type_ "button"
        , onClick msg
        , disabled isDisabled
        ]
        [ text labelText ]


researchToggle : Config -> Html Msg
researchToggle config =
    let
        enabled =
            Maybe.withDefault False config.research
    in
    button
        [ classList [ ( "button composer-research", True ), ( "active", enabled ) ]
        , type_ "button"
        , attribute "aria-label" "Research"
        , attribute "aria-pressed"
            (if enabled then
                "true"

             else
                "false"
            )
        , onClick (ResearchToggled (not enabled))
        ]
        [ text
            (if enabled then
                "Research on"

             else
                "Research off"
            )
        ]


runningActions : Config -> List (Html Msg)
runningActions config =
    let
        canSend =
            String.trim config.composer.draft /= ""

        modes =
            List.filterMap identity
                [ if config.capabilities.steer then
                    Just (composerButton "button composer-steer" "Steer" (Prompt (Just "steer")) (not (canSend && config.capabilities.prompt)))

                  else
                    Nothing
                , if config.capabilities.followUp then
                    Just (composerButton "button composer-follow-up" "Follow-up" (Prompt (Just "followUp")) (not (canSend && config.capabilities.prompt)))

                  else
                    Nothing
                ]
    in
    div [ class "composer-run-modes" ] modes
        :: List.filterMap identity
            [ if config.capabilities.abort then
                Just (composerButton "button danger composer-abort" "Abort" Abort False)

              else
                Nothing
            ]


queueActions : Config -> List (Html Msg)
queueActions config =
    if canClearQueue config then
        [ composerButton "button composer-clear" "Clear queued" ClearQueue False ]

    else
        []


phoneQueue : Config -> Html Msg
phoneQueue config =
    if canClearQueue config then
        div [ class "composer-phone-queue glass-island" ]
            [ compactQueueSummary config.queue
            , composerButton "button composer-phone-clear" "Clear queued" ClearQueue False
            ]

    else
        text ""


canClearQueue : Config -> Bool
canClearQueue config =
    not (List.isEmpty config.queue) && (config.capabilities.steer || config.capabilities.followUp)


compactQueueSummary : List QueueItem -> Html msg
compactQueueSummary queueItems =
    let
        pending =
            List.filter isQueuePending queueItems

        steerCount =
            List.length (List.filter (\item -> item.mode == QueueSteer) pending)

        followUpCount =
            List.length (List.filter (\item -> item.mode == QueueFollowUp) pending)
        failedCount =
            List.length queueItems - List.length pending

        counts =
            [ ( "Steer", steerCount ), ( "Follow-up", followUpCount ), ( "Not sent", failedCount ) ]
                |> List.filter (\( _, count ) -> count > 0)
                |> List.map (\( name, count ) -> name ++ " " ++ String.fromInt count)
    in
    span [ class "composer-queue-summary composer-phone-queue-summary" ]
        [ text (String.join " · " counts) ]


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


{-| Model and thinking controls shared by the composer and session drawer. -}
sessionSettings : Config -> List (Html Msg)
sessionSettings config =
    List.filterMap identity
        [ if config.capabilities.model then
            Just (modelSelect config)

          else
            Nothing
        , if config.capabilities.thinking then
            Just (thinkingSelect config)

          else
            Nothing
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
