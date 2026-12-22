module PiWebchat.Internal.Markdown exposing
    ( toHtml
    )

{-| Markdown parsing and safe HTML rendering.

# Render

@docs toHtml

-}

import Html exposing (Html)
import Html.Attributes as Attr
import Markdown.Block as Block
import Markdown.Html
import Markdown.Parser
import Markdown.Renderer as Renderer
import PiWebchat.Internal.Highlight as Highlight


{-| Parse Markdown and render it without allowing raw HTML elements through.
-}
toHtml : String -> Html msg
toHtml input =
    case Markdown.Parser.parse input of
        Ok blocks ->
            case Renderer.render renderer (sanitizeBlocks blocks) of
                Ok rendered ->
                    Html.div [] rendered

                Err _ ->
                    Html.text input

        Err _ ->
            Html.text input


renderer : Renderer.Renderer (Html msg)
renderer =
    let
        defaultRenderer =
            Renderer.defaultHtmlRenderer
    in
    { defaultRenderer
        | codeBlock = renderCodeBlock
        , link = renderLink
        , html = Markdown.Html.oneOf []
    }


renderCodeBlock : { body : String, language : Maybe String } -> Html msg
renderCodeBlock { body, language } =
    Highlight.codeBlock (Maybe.withDefault "" language) body


renderLink : { title : Maybe String, destination : String } -> List (Html msg) -> Html msg
renderLink link children =
    let
        baseAttributes =
            [ Attr.href link.destination
            , Attr.target "_blank"
            , Attr.rel "noopener"
            ]
    in
    case link.title of
        Just title ->
            Html.a (baseAttributes ++ [ Attr.title title ]) children

        Nothing ->
            Html.a baseAttributes children


sanitizeBlocks : List Block.Block -> List Block.Block
sanitizeBlocks blocks =
    blocks |> List.concatMap sanitizeBlock


sanitizeBlock : Block.Block -> List Block.Block
sanitizeBlock block =
    case block of
        Block.Heading level inlines ->
            [ Block.Heading level (sanitizeInlines inlines) ]

        Block.Paragraph inlines ->
            [ Block.Paragraph (sanitizeInlines inlines) ]

        Block.BlockQuote nested ->
            [ Block.BlockQuote (sanitizeBlocks nested) ]

        Block.UnorderedList spacing items ->
            [ Block.UnorderedList spacing (List.map sanitizeListItem items) ]

        Block.OrderedList spacing startingIndex items ->
            [ Block.OrderedList spacing startingIndex (List.map sanitizeBlocks items) ]

        Block.Table header rows ->
            [ Block.Table
                (List.map sanitizeTableHeader header)
                (List.map (List.map sanitizeInlines) rows)
            ]

        Block.HtmlBlock html ->
            sanitizeHtmlBlock html

        _ ->
            [ block ]


sanitizeListItem : Block.ListItem Block.Block -> Block.ListItem Block.Block
sanitizeListItem (Block.ListItem task children) =
    Block.ListItem task (sanitizeBlocks children)


sanitizeTableHeader : { label : List Block.Inline, alignment : Maybe Block.Alignment } -> { label : List Block.Inline, alignment : Maybe Block.Alignment }
sanitizeTableHeader header =
    { label = sanitizeInlines header.label
    , alignment = header.alignment
    }


sanitizeHtmlBlock : Block.Html Block.Block -> List Block.Block
sanitizeHtmlBlock html =
    case html of
        Block.HtmlElement _ _ children ->
            sanitizeBlocks children

        _ ->
            []


sanitizeInlines : List Block.Inline -> List Block.Inline
sanitizeInlines inlines =
    inlines |> List.filterMap sanitizeInline


sanitizeInline : Block.Inline -> Maybe Block.Inline
sanitizeInline inline =
    case inline of
        Block.HtmlInline html ->
            case html of
                Block.HtmlElement _ _ children ->
                    let
                        text =
                            blocksToText children
                    in
                    if String.isEmpty text then
                        Nothing

                    else
                        Just (Block.Text text)

                _ ->
                    Nothing

        Block.Link destination title children ->
            Just (Block.Link destination title (sanitizeInlines children))

        Block.Image source title children ->
            Just (Block.Image source title (sanitizeInlines children))

        Block.Emphasis children ->
            Just (Block.Emphasis (sanitizeInlines children))

        Block.Strong children ->
            Just (Block.Strong (sanitizeInlines children))

        Block.Strikethrough children ->
            Just (Block.Strikethrough (sanitizeInlines children))

        _ ->
            Just inline


blocksToText : List Block.Block -> String
blocksToText blocks =
    blocks
        |> List.map blockToText
        |> List.filter (not << String.isEmpty)
        |> String.join " "


blockToText : Block.Block -> String
blockToText block =
    case block of
        Block.Paragraph inlines ->
            Block.extractInlineText inlines

        Block.Heading _ inlines ->
            Block.extractInlineText inlines

        Block.CodeBlock { body } ->
            body

        Block.BlockQuote nested ->
            blocksToText nested

        Block.UnorderedList _ items ->
            items
                |> List.map
                    (\(Block.ListItem _ children) ->
                        blocksToText children
                    )
                |> String.join " "

        Block.OrderedList _ _ items ->
            items |> List.map blocksToText |> String.join " "

        Block.Table header rows ->
            let
                headerText =
                    header |> List.map (\{ label } -> Block.extractInlineText label)

                rowText =
                    rows |> List.concatMap (List.map Block.extractInlineText)
            in
            String.join " " (headerText ++ rowText)

        Block.HtmlBlock html ->
            htmlToText html

        Block.ThematicBreak ->
            ""


htmlToText : Block.Html Block.Block -> String
htmlToText html =
    case html of
        Block.HtmlElement _ _ children ->
            blocksToText children

        _ ->
            ""
