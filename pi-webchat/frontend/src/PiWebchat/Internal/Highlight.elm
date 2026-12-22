module PiWebchat.Internal.Highlight exposing
    ( block
    , codeBlock
    )

{-| Syntax highlighting primitives used by the public highlighter and Markdown renderer.

# Render

@docs block, codeBlock

-}

import Html exposing (Html, Attribute)
import Html.Attributes as Attr


{-| Render a highlighted code block without a Markdown-specific class.
-}
block : String -> String -> Html msg
block language code =
    render [] language code


{-| Render a highlighted code block with the Markdown code class.
-}
codeBlock : String -> String -> Html msg
codeBlock language code =
    render [ Attr.class "code" ] language code


type Family
    = CLike
    | Script
    | Nix
    | Sql
    | Lua
    | Haskell
    | HtmlFamily
    | CssFamily
    | MarkdownFamily
    | DiffFamily


type TokenKind
    = PlainText
    | KeywordToken
    | StringToken
    | CommentToken
    | NumberToken
    | TypeToken


type alias Token =
    { kind : TokenKind
    , text : String
    }


makeToken : TokenKind -> String -> Token
makeToken kind text =
    { kind = kind, text = text }


render : List (Attribute msg) -> String -> String -> Html msg
render attributes language code =
    case languageFamily language of
        Nothing ->
            Html.pre attributes [ Html.code [] [ Html.text code ] ]

        Just family ->
            Html.pre attributes
                [ Html.code [] (tokenize family code |> List.map tokenToHtml) ]


tokenToHtml : Token -> Html msg
tokenToHtml token =
    case token.kind of
        PlainText ->
            Html.text token.text

        KeywordToken ->
            highlightedSpan "hk" token.text

        StringToken ->
            highlightedSpan "hs" token.text

        CommentToken ->
            highlightedSpan "hc" token.text

        NumberToken ->
            highlightedSpan "hn" token.text

        TypeToken ->
            highlightedSpan "ht" token.text


highlightedSpan : String -> String -> Html msg
highlightedSpan className text =
    Html.span [ Attr.class className ] [ Html.text text ]


languageFamily : String -> Maybe Family
languageFamily language =
    language
        |> String.trim
        |> String.toLower
        |> normalizedLanguageName
        |> familyForName


normalizedLanguageName : String -> String
normalizedLanguageName name =
    let
        firstWord =
            name
                |> String.words
                |> List.head
                |> Maybe.withDefault ""

        withoutPrefix =
            if String.startsWith "language-" firstWord then
                String.dropLeft 9 firstWord

            else
                firstWord
    in
    if String.startsWith "." withoutPrefix then
        String.dropLeft 1 withoutPrefix

    else
        withoutPrefix


familyForName : String -> Maybe Family
familyForName name =
    languageAliases
        |> List.filterMap
            (\( alias, family ) ->
                if alias == name then
                    Just family

                else
                    Nothing
            )
        |> List.head


languageAliases : List ( String, Family )
languageAliases =
    [ ( "js", CLike )
    , ( "javascript", CLike )
    , ( "jsx", CLike )
    , ( "ts", CLike )
    , ( "typescript", CLike )
    , ( "tsx", CLike )
    , ( "json", CLike )
    , ( "jsonc", CLike )
    , ( "c", CLike )
    , ( "h", CLike )
    , ( "cpp", CLike )
    , ( "c++", CLike )
    , ( "cc", CLike )
    , ( "cxx", CLike )
    , ( "java", CLike )
    , ( "rs", CLike )
    , ( "rust", CLike )
    , ( "go", CLike )
    , ( "golang", CLike )
    , ( "c-like", CLike )
    , ( "py", Script )
    , ( "python", Script )
    , ( "python3", Script )
    , ( "ruby", Script )
    , ( "rb", Script )
    , ( "sh", Script )
    , ( "shell", Script )
    , ( "bash", Script )
    , ( "zsh", Script )
    , ( "ksh", Script )
    , ( "fish", Script )
    , ( "yaml", Script )
    , ( "yml", Script )
    , ( "toml", Script )
    , ( "nix", Nix )
    , ( "sql", Sql )
    , ( "mysql", Sql )
    , ( "postgres", Sql )
    , ( "postgresql", Sql )
    , ( "sqlite", Sql )
    , ( "lua", Lua )
    , ( "hs", Haskell )
    , ( "haskell", Haskell )
    , ( "elm", Haskell )
    , ( "html", HtmlFamily )
    , ( "htm", HtmlFamily )
    , ( "xml", HtmlFamily )
    , ( "css", CssFamily )
    , ( "scss", CssFamily )
    , ( "sass", CssFamily )
    , ( "md", MarkdownFamily )
    , ( "markdown", MarkdownFamily )
    , ( "diff", DiffFamily )
    ]


tokenize : Family -> String -> List Token
tokenize family code =
    scan family (String.toList code) [] []


scan : Family -> List Char -> List Char -> List Token -> List Token
scan family chars plainReversed tokensReversed =
    case chars of
        [] ->
            List.reverse (flushPlain plainReversed tokensReversed)

        _ ->
            case specialToken family chars of
                Just ( kind, text, rest ) ->
                    scan family rest [] (makeToken kind text :: flushPlain plainReversed tokensReversed)

                Nothing ->
                    case chars of
                        [] ->
                            List.reverse (flushPlain plainReversed tokensReversed)

                        char :: rest ->
                            if isIdentifierStart char then
                                let
                                    ( word, remaining ) =
                                        consumeIdentifier family chars []

                                    kind =
                                        classifyIdentifier family word
                                in
                                scan family remaining [] (makeToken kind word :: flushPlain plainReversed tokensReversed)

                            else
                                scan family rest (char :: plainReversed) tokensReversed


flushPlain : List Char -> List Token -> List Token
flushPlain plainReversed tokensReversed =
    case plainReversed of
        [] ->
            tokensReversed

        _ ->
            makeToken PlainText (String.fromList (List.reverse plainReversed)) :: tokensReversed


specialToken : Family -> List Char -> Maybe ( TokenKind, String, List Char )
specialToken family chars =
    case blockCommentStart family chars of
        Just ( opening, closing, rest ) ->
            let
                ( text, remaining ) =
                    consumeDelimited False
                        (String.toList closing)
                        rest
                        (List.reverse (String.toList opening))
            in
            Just ( CommentToken, text, remaining )

        Nothing ->
            case lineCommentStart family chars of
                Just ( marker, rest ) ->
                    let
                        ( text, remaining ) =
                            consumeLineComment rest (List.reverse (String.toList marker))
                    in
                    Just ( CommentToken, text, remaining )

                Nothing ->
                    case stringStart family chars of
                        Just ( opening, closing, rest ) ->
                            let
                                ( text, remaining ) =
                                    consumeDelimited True
                                        (String.toList closing)
                                        rest
                                        (List.reverse (String.toList opening))
                            in
                            Just ( StringToken, text, remaining )

                        Nothing ->
                            if numberStart chars then
                                let
                                    ( text, remaining ) =
                                        consumeNumber chars []
                                in
                                Just ( NumberToken, text, remaining )

                            else
                                Nothing


blockCommentStart : Family -> List Char -> Maybe ( String, String, List Char )
blockCommentStart family chars =
    findBlockComment (blockComments family) chars


findBlockComment : List ( String, String ) -> List Char -> Maybe ( String, String, List Char )
findBlockComment delimiters chars =
    case delimiters of
        [] ->
            Nothing

        ( opening, closing ) :: rest ->
            case stripPrefix (String.toList opening) chars of
                Just remaining ->
                    Just ( opening, closing, remaining )

                Nothing ->
                    findBlockComment rest chars


lineCommentStart : Family -> List Char -> Maybe ( String, List Char )
lineCommentStart family chars =
    findDelimiter (lineComments family) chars


stringStart : Family -> List Char -> Maybe ( String, String, List Char )
stringStart family chars =
    findStringDelimiter (stringDelimiters family) chars


findStringDelimiter : List ( String, String ) -> List Char -> Maybe ( String, String, List Char )
findStringDelimiter delimiters chars =
    case delimiters of
        [] ->
            Nothing

        ( opening, closing ) :: rest ->
            case stripPrefix (String.toList opening) chars of
                Just remaining ->
                    Just ( opening, closing, remaining )

                Nothing ->
                    findStringDelimiter rest chars


findDelimiter : List String -> List Char -> Maybe ( String, List Char )
findDelimiter delimiters chars =
    case delimiters of
        [] ->
            Nothing

        delimiter :: rest ->
            case stripPrefix (String.toList delimiter) chars of
                Just remaining ->
                    Just ( delimiter, remaining )

                Nothing ->
                    findDelimiter rest chars


stripPrefix : List Char -> List Char -> Maybe (List Char)
stripPrefix prefix chars =
    case ( prefix, chars ) of
        ( [], rest ) ->
            Just rest

        ( expected :: expectedRest, actual :: actualRest ) ->
            if expected == actual then
                stripPrefix expectedRest actualRest

            else
                Nothing

        _ ->
            Nothing


consumeDelimited : Bool -> List Char -> List Char -> List Char -> ( String, List Char )
consumeDelimited escaped closing chars reversedText =
    case stripPrefix closing chars of
        Just rest ->
            ( String.fromList (List.reverse (List.reverse closing ++ reversedText)), rest )

        Nothing ->
            case chars of
                [] ->
                    ( String.fromList (List.reverse reversedText), [] )

                '\\' :: rest ->
                    if escaped then
                        case rest of
                            [] ->
                                ( String.fromList (List.reverse ('\\' :: reversedText)), [] )

                            char :: remaining ->
                                consumeDelimited escaped closing remaining (char :: '\\' :: reversedText)

                    else
                        consumeDelimited escaped closing rest ('\\' :: reversedText)

                char :: rest ->
                    consumeDelimited escaped closing rest (char :: reversedText)


consumeLineComment : List Char -> List Char -> ( String, List Char )
consumeLineComment chars reversedText =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if char == '\n' || char == '\r' then
                ( String.fromList (List.reverse reversedText), chars )

            else
                consumeLineComment rest (char :: reversedText)


numberStart : List Char -> Bool
numberStart chars =
    case chars of
        char :: rest ->
            if Char.isDigit char then
                True

            else if char == '.' then
                case rest of
                    next :: _ ->
                        Char.isDigit next

                    [] ->
                        False

            else
                False

        [] ->
            False


consumeNumber : List Char -> List Char -> ( String, List Char )
consumeNumber chars reversedText =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if Char.isAlphaNum char || char == '_' || char == '.' then
                consumeNumber rest (char :: reversedText)

            else if (char == '+' || char == '-') && followsExponent reversedText then
                consumeNumber rest (char :: reversedText)

            else
                ( String.fromList (List.reverse reversedText), chars )


followsExponent : List Char -> Bool
followsExponent reversedText =
    case reversedText of
        char :: _ ->
            char == 'e' || char == 'E' || char == 'p' || char == 'P'

        [] ->
            False


isIdentifierStart : Char -> Bool
isIdentifierStart char =
    Char.isAlpha char || char == '_' || char == '$'


isIdentifierChar : Family -> Char -> Bool
isIdentifierChar family char =
    Char.isAlphaNum char
        || char == '_'
        || char == '$'
        || char == '?'
        || char == '!'
        || ((family == CssFamily || family == HtmlFamily) && char == '-')


consumeIdentifier : Family -> List Char -> List Char -> ( String, List Char )
consumeIdentifier family chars reversedText =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if isIdentifierChar family char then
                consumeIdentifier family rest (char :: reversedText)

            else
                ( String.fromList (List.reverse reversedText), chars )


classifyIdentifier : Family -> String -> TokenKind
classifyIdentifier family word =
    if isKeyword family word then
        KeywordToken

    else if isType family word then
        TypeToken

    else
        PlainText


isKeyword : Family -> String -> Bool
isKeyword family word =
    List.member word (keywords family)
        || (caseInsensitive family && List.member (String.toLower word) (keywords family))


isType : Family -> String -> Bool
isType family word =
    List.member word (types family)
        || (caseInsensitive family && List.member (String.toLower word) (types family))


caseInsensitive : Family -> Bool
caseInsensitive family =
    family == Sql || family == HtmlFamily || family == CssFamily


blockComments : Family -> List ( String, String )
blockComments family =
    case family of
        CLike ->
            [ ( "/*", "*/" ) ]

        Script ->
            []

        Nix ->
            [ ( "/*", "*/" ) ]

        Sql ->
            [ ( "/*", "*/" ) ]

        Lua ->
            [ ( "--[[", "]]" ), ( "--[=[", "]=]" ) ]

        Haskell ->
            [ ( "{-", "-}" ) ]

        HtmlFamily ->
            [ ( "<!--", "-->" ) ]

        CssFamily ->
            [ ( "/*", "*/" ) ]

        MarkdownFamily ->
            [ ( "<!--", "-->" ) ]

        DiffFamily ->
            []


lineComments : Family -> List String
lineComments family =
    case family of
        CLike ->
            [ "//" ]

        Script ->
            [ "#" ]

        Nix ->
            [ "#" ]

        Sql ->
            [ "--" ]

        Lua ->
            [ "--" ]

        Haskell ->
            [ "--" ]

        HtmlFamily ->
            []

        CssFamily ->
            []

        MarkdownFamily ->
            []

        DiffFamily ->
            []


stringDelimiters : Family -> List ( String, String )
stringDelimiters family =
    case family of
        CLike ->
            [ ( "\"", "\"" ), ( "'", "'" ), ( "`", "`" ) ]

        Script ->
            [ ( "\"", "\"" ), ( "'", "'" ), ( "`", "`" ) ]

        Nix ->
            [ ( "\"", "\"" ), ( "''", "''" ) ]

        Sql ->
            [ ( "'", "'" ), ( "\"", "\"" ), ( "`", "`" ) ]

        Lua ->
            [ ( "[[", "]]" ), ( "\"", "\"" ), ( "'", "'" ) ]

        Haskell ->
            [ ( "\"", "\"" ), ( "'", "'" ) ]

        HtmlFamily ->
            [ ( "\"", "\"" ), ( "'", "'" ) ]

        CssFamily ->
            [ ( "\"", "\"" ), ( "'", "'" ) ]

        MarkdownFamily ->
            [ ( "`", "`" ), ( "\"", "\"" ), ( "'", "'" ) ]

        DiffFamily ->
            []


keywords : Family -> List String
keywords family =
    case family of
        CLike ->
            [ "async", "await", "break", "case", "catch", "class", "const", "continue"
            , "debugger", "default", "delete", "do", "else", "enum", "export", "extends"
            , "false", "finally", "for", "from", "function", "if", "implements", "import"
            , "in", "instanceof", "interface", "let", "new", "null", "of", "package"
            , "private", "protected", "public", "return", "static", "super", "switch"
            , "this", "throw", "true", "try", "type", "typeof", "var", "while", "with"
            , "yield"
            ]

        Script ->
            [ "and", "as", "assert", "async", "await", "begin", "break", "case", "class"
            , "def", "defined?", "del", "elif", "else", "elsif", "end", "ensure", "except"
            , "False", "false", "fi", "for", "from", "function", "if", "in", "is", "lambda"
            , "module", "next", "nil", "not", "None", "nonlocal", "or", "pass", "raise"
            , "redo", "rescue", "retry", "return", "self", "super", "then", "True", "true"
            , "undef", "unless", "until", "when", "while", "with", "yield"
            ]

        Nix ->
            [ "assert", "else", "if", "inherit", "let", "or", "rec", "then", "with" ]

        Sql ->
            [ "add", "all", "alter", "and", "as", "begin", "by", "case", "commit"
            , "create", "delete", "distinct", "drop", "else", "end", "foreign", "from"
            , "full", "group", "having", "in", "index", "inner", "insert", "into", "is"
            , "join", "left", "like", "limit", "not", "null", "offset", "on", "or"
            , "order", "outer", "primary", "references", "return", "right", "rollback"
            , "select", "set", "table", "transaction", "union", "update", "values", "view"
            , "when", "where"
            ]

        Lua ->
            [ "and", "break", "do", "else", "elseif", "end", "false", "for", "function"
            , "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then"
            , "true", "until", "while"
            ]

        Haskell ->
            [ "alias", "as", "case", "class", "data", "default", "deriving", "do", "else"
            , "exposing", "foreign", "if", "import", "in", "infix", "infixl", "infixr"
            , "instance", "let", "module", "newtype", "of", "port", "then", "type", "where"
            ]

        HtmlFamily ->
            [ "doctype" ]

        CssFamily ->
            [ "charset", "import", "inherit", "initial", "keyframes", "media", "namespace"
            , "revert", "supports", "unset"
            ]

        MarkdownFamily ->
            []

        DiffFamily ->
            []


types : Family -> List String
types family =
    case family of
        CLike ->
            [ "Array", "Boolean", "Number", "Object", "Promise", "String", "any", "array"
            , "bigint", "bool", "boolean", "char", "const", "double", "float", "int"
            , "long", "never", "unknown", "uint8_t", "unsigned", "void"
            ]

        Script ->
            [ "Array", "Hash", "Integer", "String", "bool", "boolean", "bytes", "complex"
            , "dict", "float", "frozenset", "int", "list", "object", "set", "str", "tuple"
            , "type"
            ]

        Nix ->
            [ "attrs", "bool", "float", "int", "list", "path", "set", "string" ]

        Sql ->
            [ "blob", "bool", "boolean", "char", "date", "decimal", "double", "float"
            , "int", "integer", "json", "numeric", "real", "text", "time", "timestamp"
            , "varchar"
            ]

        Lua ->
            [ "boolean", "function", "number", "string", "table", "thread", "userdata" ]

        Haskell ->
            [ "Bool", "Char", "Double", "Float", "Int", "Integer", "IO", "List", "Maybe"
            , "Ordering", "Result", "String", "bool", "char", "float", "int", "list"
            , "maybe", "string"
            ]

        HtmlFamily ->
            [ "a", "body", "button", "div", "h1", "h2", "h3", "head", "html", "li"
            , "ol", "p", "script", "span", "style", "table", "tbody", "td", "th", "thead"
            , "tr", "ul"
            ]

        CssFamily ->
            [ "absolute", "auto", "background", "block", "color", "display", "flex", "fixed"
            , "grid", "height", "inline", "margin", "none", "padding", "position", "relative"
            , "static", "width"
            ]

        MarkdownFamily ->
            []

        DiffFamily ->
            []
