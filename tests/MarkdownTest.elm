module MarkdownTest exposing (suite)

import Expect
import Html.Attributes as Attr
import PiWebchat.Markdown as Markdown
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Markdown"
        [ test "renders headings and paragraphs" <| \_ ->
            Markdown.toHtml "# Title\n\nSome **bold** text."
                |> Query.fromHtml
                |> Query.find [ Selector.tag "h1" ]
                |> Query.has [ Selector.text "Title" ]
        , test "renders lists" <| \_ ->
            Markdown.toHtml "- one\n- two"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "li" ]
                |> Query.count (Expect.equal 2)
        , test "renders tables" <| \_ ->
            Markdown.toHtml "| A | B |\n| - | - |\n| 1 | 2 |"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "th" ]
                |> Query.count (Expect.equal 2)
        , test "renders fenced code with the code class" <| \_ ->
            Markdown.toHtml "```js\nconst answer = 42;\n```"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "pre", Selector.class "code" ]
                |> Query.has [ Selector.tag "code" ]
        , test "highlights fenced code" <| \_ ->
            Markdown.toHtml "```js\nconst answer = 42;\n```"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hk" ]
                |> Query.count (Expect.equal 1)
        , test "renders inline code as escaped text" <| \_ ->
            Markdown.toHtml "Use `<tag>` here."
                |> Query.fromHtml
                |> Query.find [ Selector.tag "code" ]
                |> Query.has [ Selector.text "<tag>" ]
        , test "opens links safely in a new tab" <| \_ ->
            Markdown.toHtml "[site](https://example.com)"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "a" ]
                |> Query.has
                    [ Selector.attribute (Attr.target "_blank")
                    , Selector.attribute (Attr.rel "noopener")
                    , Selector.text "site"
                    ]
        , test "does not render raw HTML elements" <| \_ ->
            Markdown.toHtml "<script>alert('x')</script>\n\n**safe**"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "script" ]
        , test "keeps safe Markdown alongside raw HTML" <| \_ ->
            Markdown.toHtml "<span>raw</span>\n\n**safe**"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "strong" ]
                |> Query.has [ Selector.text "safe" ]
        , test "handles inline raw HTML without losing Markdown" <| \_ ->
            Markdown.toHtml "before <span>raw</span> after **safe**"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "strong" ]
                |> Query.has [ Selector.text "safe" ]
        , test "does not render inline raw HTML elements" <| \_ ->
            Markdown.toHtml "before <span>raw</span> after"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "span" ]
        ]
