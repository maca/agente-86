module TasksTest exposing (suite)

import Expect
import Html.Attributes as Attr
import PiWebchat.Protocol as Protocol
import PiWebchat.Tasks as Tasks
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Tasks"
        [ describe "state" stateTests
        , describe "view" viewTests
        ]


stateTests : List Test
stateTests =
    [ test "starts closed with no task selected" <| \_ ->
        Expect.equal False (Tasks.isOpen Tasks.init)
    , test "toggles the drawer open and closed" <| \_ ->
        let
            opened =
                Tasks.update Tasks.ToggleDrawer Tasks.init

            closed =
                Tasks.update Tasks.CloseDrawer opened
        in
        Expect.all
            [ \model -> Expect.equal True (Tasks.isOpen model)
            , \model -> Expect.equal False (Tasks.isOpen closed)
            ]
            opened
    , test "selecting a task expands it and selecting it again collapses it" <| \_ ->
        let
            selected =
                Tasks.update (Tasks.ToggleTask "1") Tasks.init

            collapsed =
                Tasks.update (Tasks.ToggleTask "1") selected
        in
        Expect.all
            [ \model ->
                Tasks.view model [ baseTask ]
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "task-item" ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-expanded" "true") ]
            , \_ ->
                Tasks.view collapsed [ baseTask ]
                    |> Query.fromHtml
                    |> Query.find [ Selector.class "task-item" ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-expanded" "false") ]
            ]
            selected
    ]


viewTests : List Test
viewTests =
    [ test "renders pending, active, and completed groups with metadata" <| \_ ->
        let
            tasks =
                [ { baseTask
                    | id = "2"
                    , subject = "Pending task"
                    , status = Protocol.TaskPending
                    , blockedBy = [ "1" ]
                  }
                , { baseTask
                    | id = "1"
                    , subject = "Active task"
                    , status = Protocol.TaskInProgress
                    , activeForm = Just "Working on it"
                    , owner = Just "agent-1"
                  }
                , { baseTask
                    | id = "3"
                    , subject = "Completed task"
                    , status = Protocol.TaskCompleted
                  }
                ]
            html =
                Tasks.view (Tasks.update Tasks.ToggleDrawer Tasks.init) tasks
        in
        Query.fromHtml html
            |> Expect.all
                [ \query -> query |> Query.findAll [ Selector.class "task-group" ] |> Query.count (Expect.equal 3)
                , \query -> query |> Query.find [ Selector.class "task-group-active" ] |> Query.find [ Selector.class "task-group-title" ] |> Query.has [ Selector.text "In progress (1)" ]
                , \query -> query |> Query.find [ Selector.class "task-subject", Selector.text "Active task" ] |> Query.has [ Selector.text "Active task" ]
                , \query -> query |> Query.find [ Selector.class "task-active-form", Selector.text "Working on it" ] |> Query.has [ Selector.text "Working on it" ]
                , \query -> query |> Query.find [ Selector.class "task-owner", Selector.text "Owner: agent-1" ] |> Query.has [ Selector.text "Owner: agent-1" ]
                , \query -> query |> Query.find [ Selector.class "task-blocked", Selector.text "Blocked by #1" ] |> Query.has [ Selector.text "Blocked by #1" ]
                , \query -> query |> Query.find [ Selector.class "task-subject", Selector.text "Completed task" ] |> Query.has [ Selector.text "Completed task" ]
                ]
    , test "shows task details only when selected" <| \_ ->
        let
            closed =
                Tasks.view Tasks.init [ baseTask ]

            selected =
                Tasks.update (Tasks.ToggleTask "1") Tasks.init

            opened =
                Tasks.view selected [ { baseTask | description = "Detailed requirements" } ]
        in
        Expect.all
            [ \_ ->
                Query.fromHtml closed
                    |> Query.hasNot [ Selector.class "task-details" ]
            , \_ ->
                Query.fromHtml opened
                    |> Query.find [ Selector.class "task-details", Selector.id "task-details-1" ]
                    |> Query.has [ Selector.text "Detailed requirements" ]
            , \_ ->
                Query.fromHtml opened
                    |> Query.find [ Selector.class "task-item" ]
                    |> Query.has [ Selector.attribute (Attr.attribute "aria-controls" "task-details-1") ]
            ]
            ()
    , test "renders an empty state when the session has no tasks" <| \_ ->
        Tasks.view Tasks.init []
            |> Query.fromHtml
            |> Query.find [ Selector.id "tasks-drawer" ]
            |> Query.has [ Selector.text "No tasks for this session." ]
    ]


baseTask : Protocol.Task
baseTask =
    { id = "1"
    , subject = "Task"
    , description = ""
    , status = Protocol.TaskPending
    , activeForm = Nothing
    , owner = Nothing
    , blocks = []
    , blockedBy = []
    , createdAt = Nothing
    , updatedAt = Nothing
    }
