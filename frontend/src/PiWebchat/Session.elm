module PiWebchat.Session exposing
    ( Session
    , fromSnapshot, setMeta, apply
    , id, meta, messages, partial, tools, toolFor, tasks, queue
    )

{-| Session state reduced from wire events.

# Build

@docs Session, fromSnapshot, setMeta, apply

# Read

@docs id, meta, messages, partial, tools, toolFor, tasks, queue

-}

import PiWebchat.Protocol exposing
    ( Block(..)
    , DeltaKind(..)
    , Message(..)
    , QueueItem
    , ServerEvent(..)
    , SessionMeta
    , Snapshot
    , Task
    , ToolState
    )


{-| An opaque session snapshot and its live updates.
-}
type Session
    = Session Snapshot


{-| Start with a decoded snapshot.
-}
fromSnapshot : Snapshot -> Session
fromSnapshot snapshot =
    Session snapshot


{-| Read the session identifier from its metadata.
-}
id : Session -> String
id (Session snapshot) =
    snapshot.meta.id


{-| Read the current session metadata.
-}
meta : Session -> SessionMeta
meta (Session snapshot) =
    snapshot.meta


{-| Read the committed messages.
-}
messages : Session -> List Message
messages (Session snapshot) =
    snapshot.messages


{-| Read the current partial message, if any.
-}
partial : Session -> Maybe Message
partial (Session snapshot) =
    snapshot.partial


{-| Read the live tool states.
-}
tools : Session -> List ToolState
tools (Session snapshot) =
    snapshot.tools


{-| Read the current harness task list.
-}
tasks : Session -> List Task
tasks (Session snapshot) =
    snapshot.tasks


{-| Read the queued steer and follow-up messages for this session.
-}
queue : Session -> List QueueItem
queue (Session snapshot) =
    snapshot.queue


{-| Find a live tool by its call identifier.
-}
toolFor : String -> Session -> Maybe ToolState
toolFor toolCallId (Session snapshot) =
    snapshot.tools
        |> List.filter (\tool -> tool.toolCallId == toolCallId)
        |> List.head


{-| Replace the session metadata.
-}
setMeta : SessionMeta -> Session -> Session
setMeta newMeta (Session snapshot) =
    Session { snapshot | meta = newMeta }


{-| Reduce one server event into the session state.
-}
apply : ServerEvent -> Session -> Session
apply event (Session snapshot) =
    case event of
        Sessions sessionMetas ->
            case findMeta snapshot.meta.id sessionMetas of
                Just newMeta ->
                    Session { snapshot | meta = newMeta }

                Nothing ->
                    Session snapshot

        Meta sessionId newMeta ->
            if sessionId == snapshot.meta.id then
                Session { snapshot | meta = newMeta }

            else
                Session snapshot

        Message sessionId message ->
            if sessionId == snapshot.meta.id then
                Session (appendMessage message snapshot)

            else
                Session snapshot

        Partial sessionId partialMessage ->
            if sessionId == snapshot.meta.id then
                Session { snapshot | partial = partialMessage }

            else
                Session snapshot

        Delta sessionId contentIndex kind delta ->
            if sessionId == snapshot.meta.id then
                Session (addDelta contentIndex kind delta snapshot)

            else
                Session snapshot

        Tool sessionId tool ->
            if sessionId == snapshot.meta.id then
                Session { snapshot | tools = upsertTool tool snapshot.tools }

            else
                Session snapshot

        Tasks sessionId taskList ->
            if sessionId == snapshot.meta.id then
                Session { snapshot | tasks = taskList }

            else
                Session snapshot

        Queue sessionId queueItems ->
            if sessionId == snapshot.meta.id then
                Session { snapshot | queue = queueItems }

            else
                Session snapshot

        Notice _ _ _ ->
            Session snapshot

        Removed _ ->
            Session snapshot

        Sequenced _ inner ->
            apply inner (Session snapshot)

        Ignored ->
            Session snapshot


appendMessage : Message -> Snapshot -> Snapshot
appendMessage message snapshot =
    let
        updatedMessages =
            snapshot.messages ++ [ message ]
    in
    case message of
        AssistantMessage _ ->
            { snapshot | messages = updatedMessages, partial = Nothing }

        ToolResultMessage result ->
            { snapshot
                | messages = updatedMessages
                , tools =
                    List.filter
                        (\tool -> tool.toolCallId /= result.toolCallId)
                        snapshot.tools
            }

        _ ->
            { snapshot | messages = updatedMessages }


addDelta : Int -> DeltaKind -> String -> Snapshot -> Snapshot
addDelta contentIndex kind delta snapshot =
    case snapshot.partial of
        Just (AssistantMessage message) ->
            case appendDelta contentIndex kind delta message.content of
                Just content ->
                    { snapshot
                        | partial =
                            Just (AssistantMessage { message | content = content })
                    }

                Nothing ->
                    snapshot

        _ ->
            snapshot


appendDelta : Int -> DeltaKind -> String -> List Block -> Maybe (List Block)
appendDelta contentIndex kind delta content =
    if contentIndex == List.length content then
        Just (content ++ [ newBlock kind delta ])

    else
        updateBlockAt contentIndex (appendToBlock kind delta) content


newBlock : DeltaKind -> String -> Block
newBlock kind delta =
    case kind of
        TextDelta ->
            Text delta

        ThinkingDelta ->
            Thinking { text = delta, redacted = False }


appendToBlock : DeltaKind -> String -> Block -> Block
appendToBlock kind delta block =
    case ( kind, block ) of
        ( TextDelta, Text text ) ->
            Text (text ++ delta)

        ( ThinkingDelta, Thinking thinking ) ->
            Thinking
                { thinking
                    | text = thinking.text ++ delta
                    , redacted = False
                }

        _ ->
            block


updateBlockAt : Int -> (Block -> Block) -> List Block -> Maybe (List Block)
updateBlockAt contentIndex update blocks =
    case ( contentIndex, blocks ) of
        ( 0, block :: rest ) ->
            Just (update block :: rest)

        ( _, [] ) ->
            Nothing

        ( index, block :: rest ) ->
            case updateBlockAt (index - 1) update rest of
                Just updated ->
                    Just (block :: updated)

                Nothing ->
                    Nothing


upsertTool : ToolState -> List ToolState -> List ToolState
upsertTool tool toolStates =
    case toolStates of
        [] ->
            [ tool ]

        existing :: rest ->
            if existing.toolCallId == tool.toolCallId then
                tool :: rest

            else
                existing :: upsertTool tool rest


findMeta : String -> List SessionMeta -> Maybe SessionMeta
findMeta sessionId sessionMetas =
    sessionMetas
        |> List.filter (\candidate -> candidate.id == sessionId)
        |> List.head
