module PiWebchat.Tasks exposing (Model, Msg(..), init, update, isOpen, view)

{-| Harness task drawer, kept separate from session and agent navigation.

# State

@docs Model, Msg, init, update, isOpen

# View

@docs view

-}

import Html exposing (Html, aside, button, div, h2, li, section, span, text, ul)
import Html.Attributes exposing (attribute, class, classList, id, type_)
import Html.Events exposing (onClick)
import PiWebchat.Protocol exposing (Task, TaskStatus(..))


{-| Drawer visibility and the task whose details are expanded.
-}
type alias Model =
    { open : Bool
    , selectedId : Maybe String
    }


{-| Task drawer interactions.
-}
type Msg
    = ToggleDrawer
    | CloseDrawer
    | ToggleTask String


{-| Start closed with no task selected.
-}
init : Model
init =
    { open = False
    , selectedId = Nothing
    }


{-| Reduce a task drawer message.
-}
update : Msg -> Model -> Model
update msg model =
    case msg of
        ToggleDrawer ->
            { model | open = not model.open }

        CloseDrawer ->
            { model | open = False }

        ToggleTask taskId ->
            if model.selectedId == Just taskId then
                { model | selectedId = Nothing }

            else
                { model | selectedId = Just taskId }


{-| Whether the drawer is expanded.
-}
isOpen : Model -> Bool
isOpen model =
    model.open


{-| Render the task drawer for the selected session.
-}
view : Model -> List Task -> Html Msg
view model tasks =
    div [ class "drawer-layer task-drawer-layer" ]
        [ if model.open then
            button
                [ class "drawer-backdrop"
                , type_ "button"
                , onClick CloseDrawer
                , attribute "aria-label" "Close tasks"
                ]
                []

          else
            text ""
        , aside
            ([ id "tasks-drawer"
             , classList
                [ ( "session-drawer", True )
                , ( "task-drawer", True )
                , ( "open", model.open )
                ]
             , attribute "aria-label" "Tasks"
             , attribute "aria-hidden" (boolAttribute (not model.open))
             ]
                ++ (if model.open then
                        []

                    else
                        [ attribute "inert" "" ]
                   )
            )
            [ div [ class "drawer-header" ]
                [ span [ class "drawer-title" ] [ text "Tasks" ]
                , button
                    [ class "button"
                    , type_ "button"
                    , onClick CloseDrawer
                    ]
                    [ text "Close" ]
                ]
            , viewSummary tasks
            , if List.isEmpty tasks then
                div [ class "drawer-empty" ] [ text "No tasks for this session." ]

              else
                div [ class "task-groups" ]
                    (List.filterMap identity
                        [ taskGroup model TaskInProgress "In progress" "task-group-active" tasks
                        , taskGroup model TaskPending "Pending" "task-group-pending" tasks
                        , taskGroup model TaskCompleted "Completed" "task-group-completed" tasks
                        ]
                    )
            ]
        ]


viewSummary : List Task -> Html Msg
viewSummary tasks =
    if List.isEmpty tasks then
        text ""

    else
        div [ class "task-summary" ]
            [ summaryCount "task-count-active" (countStatus TaskInProgress tasks) "in progress"
            , summaryCount "task-count-pending" (countStatus TaskPending tasks) "pending"
            , summaryCount "task-count-completed" (countStatus TaskCompleted tasks) "completed"
            ]


summaryCount : String -> Int -> String -> Html Msg
summaryCount className count label =
    span [ class ("task-count " ++ className) ]
        [ text (String.fromInt count ++ " " ++ label) ]


countStatus : TaskStatus -> List Task -> Int
countStatus status tasks =
    tasks
        |> List.filter (\task -> task.status == status)
        |> List.length


taskGroup : Model -> TaskStatus -> String -> String -> List Task -> Maybe (Html Msg)
taskGroup model status title groupClass tasks =
    let
        matching =
            List.filter (\task -> task.status == status) tasks
    in
    if List.isEmpty matching then
        Nothing

    else
        Just
            (section
                [ class ("task-group " ++ groupClass)
                , attribute "aria-label" title
                ]
                [ h2 [ class "task-group-title" ]
                    [ text (title ++ " (" ++ String.fromInt (List.length matching) ++ ")") ]
                , ul [ class "task-list" ] (List.map (taskItem model) matching)
                ]
            )


taskItem : Model -> Task -> Html Msg
taskItem model task =
    let
        selected =
            model.selectedId == Just task.id

        detailsId =
            "task-details-" ++ task.id
    in
    li [ class "task-list-item" ]
        [ button
            [ classList
                [ ( "task-item", True )
                , ( "selected", selected )
                , ( "task-item-active", task.status == TaskInProgress )
                , ( "task-item-completed", task.status == TaskCompleted )
                ]
            , type_ "button"
            , onClick (ToggleTask task.id)
            , attribute "aria-expanded" (boolAttribute selected)
            , attribute "aria-controls" detailsId
            ]
            [ div [ class "task-item-top" ]
                [ span
                    [ class ("task-status-dot task-status-" ++ statusClass task.status)
                    , attribute "aria-hidden" "true"
                    ]
                    [ text (statusGlyph task.status) ]
                , span [ class "task-id" ] [ text ("#" ++ task.id) ]
                , span [ class "task-subject" ] [ text task.subject ]
                , span [ class "task-status-label" ] [ text (statusLabel task.status) ]
                ]
            , viewTaskMeta task
            ]
        , if selected then
            viewTaskDetails task detailsId

          else
            text ""
        ]


viewTaskMeta : Task -> Html Msg
viewTaskMeta task =
    let
        items =
            List.filterMap identity
                [ Maybe.map
                    (\form -> span [ class "task-active-form" ] [ text form ])
                    task.activeForm
                , Maybe.map
                    (\owner -> span [ class "task-owner" ] [ text ("Owner: " ++ owner) ])
                    task.owner
                , if List.isEmpty task.blockedBy then
                    Nothing

                  else
                    Just
                        (span [ class "task-blocked" ]
                            [ text ("Blocked by " ++ formatTaskIds task.blockedBy) ]
                        )
                ]
    in
    if List.isEmpty items then
        text ""

    else
        div [ class "task-item-meta" ] items


viewTaskDetails : Task -> String -> Html Msg
viewTaskDetails task detailsId =
    let
        rows =
            List.filterMap identity
                [ Maybe.map (detailRow "Owner") task.owner
                , Maybe.map (detailRow "Active form") task.activeForm
                , if List.isEmpty task.blockedBy then
                    Nothing

                  else
                    Just (detailRow "Blocked by" (formatTaskIds task.blockedBy))
                , if List.isEmpty task.blocks then
                    Nothing

                  else
                    Just (detailRow "Blocks" (formatTaskIds task.blocks))
                ]
    in
    div
        [ id detailsId
        , class "task-details"
        , attribute "role" "region"
        , attribute "aria-label" ("Task #" ++ task.id ++ " details")
        ]
        [ if String.isEmpty task.description then
            text ""

          else
            div [ class "task-description" ] [ text task.description ]
        , if List.isEmpty rows then
            text ""

          else
            div [ class "task-detail-meta" ] rows
        ]


detailRow : String -> String -> Html Msg
detailRow label value =
    div [ class "task-detail-row" ]
        [ span [ class "task-detail-label" ] [ text (label ++ ":") ]
        , span [ class "task-detail-value" ] [ text value ]
        ]


formatTaskIds : List String -> String
formatTaskIds ids =
    ids
        |> List.map (\taskId -> "#" ++ taskId)
        |> String.join ", "


statusClass : TaskStatus -> String
statusClass status =
    case status of
        TaskInProgress ->
            "in-progress"

        TaskPending ->
            "pending"

        TaskCompleted ->
            "completed"


statusLabel : TaskStatus -> String
statusLabel status =
    case status of
        TaskInProgress ->
            "in progress"

        TaskPending ->
            "pending"

        TaskCompleted ->
            "completed"


statusGlyph : TaskStatus -> String
statusGlyph status =
    case status of
        TaskInProgress ->
            "●"

        TaskPending ->
            "○"

        TaskCompleted ->
            "✓"


boolAttribute : Bool -> String
boolAttribute value =
    if value then
        "true"

    else
        "false"
