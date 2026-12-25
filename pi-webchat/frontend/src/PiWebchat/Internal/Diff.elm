module PiWebchat.Internal.Diff exposing
    ( Line
    , LineKind(..)
    , Side(..)
    , parse
    , side
    , view
    , viewFor
    )

{-| Diff parsing and rendering, for unified diffs and for the numbered display
format of pi's edit tool ("+12 code", " 12 code", "    ..."). Old and new lexical states advance
independently so a changed multiline construct cannot colour the other side.
-}

import Html exposing (Html)
import Html.Attributes as Attr
import PiWebchat.Internal.Highlight as Highlight


type Side
    = Old
    | New


type LineKind
    = FileHeader
    | HunkHeader
    | Addition
    | Deletion
    | Context
    | Meta
    | Gap


type alias Line =
    { kind : LineKind
    , number : String
    , text : String
    , language : Maybe Highlight.Language
    }


type alias ParseState =
    { hint : Maybe Highlight.Language
    , path : Maybe String
    , inHunk : Bool
    }


view : String -> Html msg
view input =
    viewFor Nothing input


viewFor : Maybe String -> String -> Html msg
viewFor path input =
    let
        parsed =
            parse path input

        allowHighlight =
            String.length input <= Highlight.maxPlainSize
    in
    Html.div [ Attr.class "diff" ]
        [ Html.div [ Attr.class "diff-lines" ]
            (renderLines allowHighlight parsed (RenderState Nothing Highlight.initialState Highlight.initialState) [])
        ]


side : Side -> String -> String -> Html msg
side whichSide languageHint code =
    let
        lang =
            Highlight.language languageHint

        allowHighlight =
            String.length code <= Highlight.maxPlainSize
    in
    Html.div
        [ Attr.class
            ("diff diff-side-body "
                ++ (case whichSide of
                        Old ->
                            "diff-side-old"

                        New ->
                            "diff-side-new"
                   )
            )
        ]
        [ Html.div [ Attr.class "diff-lines" ]
            (sideLines whichSide lang allowHighlight (String.split "\n" code) Highlight.initialState [])
        ]


parse : Maybe String -> String -> List Line
parse path input =
    let
        hint =
            Maybe.andThen Highlight.language path

        rawLines =
            input
                |> String.replace "\u{000D}\n" "\n"
                |> String.split "\n"
    in
    if isNumbered rawLines then
        List.map (parseNumberedLine hint) rawLines

    else
        parseLines (ParseState hint Nothing False) [] rawLines


isNumbered : List String -> Bool
isNumbered rawLines =
    case rawLines of
        first :: rest ->
            if isGap first then
                isNumbered rest

            else
                splitNumber first /= Nothing

        [] ->
            False


isGap : String -> Bool
isGap raw =
    String.startsWith " " raw && String.trim raw == "..."


{-| The line number, padding included, and the code after it.
-}
splitNumber : String -> Maybe ( String, String )
splitNumber raw =
    let
        body =
            String.dropLeft 1 raw

        padding =
            String.length body - String.length (String.trimLeft body)

        digits =
            digitCount (String.dropLeft padding body) 0

        width =
            padding + digits
    in
    if List.member (String.left 1 raw) [ "+", "-", " " ] && digits > 0 && String.slice width (width + 1) body == " " then
        Just ( String.left width body, String.dropLeft (width + 1) body )

    else
        Nothing


digitCount : String -> Int -> Int
digitCount value count =
    case String.uncons value of
        Just ( char, rest ) ->
            if Char.isDigit char then
                digitCount rest (count + 1)

            else
                count

        Nothing ->
            count


parseNumberedLine : Maybe Highlight.Language -> String -> Line
parseNumberedLine lang raw =
    case ( isGap raw, splitNumber raw ) of
        ( False, Just ( number, code ) ) ->
            case String.left 1 raw of
                "+" ->
                    Line Addition (number ++ " ") ("+" ++ code) lang

                "-" ->
                    Line Deletion (number ++ " ") ("-" ++ code) lang

                _ ->
                    Line Context (number ++ " ") (" " ++ code) lang

        _ ->
            Line Gap "" raw lang


parseLines : ParseState -> List Line -> List String -> List Line
parseLines state reversedLines rawLines =
    case rawLines of
        [] ->
            List.reverse reversedLines

        raw :: rest ->
            let
                ( nextState, line ) =
                    parseLine state raw
            in
            parseLines nextState (line :: reversedLines) rest


parseLine : ParseState -> String -> ( ParseState, Line )
parseLine state raw =
    if String.startsWith "diff --git " raw then
        let
            path =
                diffGitPath raw

            nextState =
                { state | path = path, inHunk = False }
        in
        ( nextState, Line FileHeader "" raw (pathLanguage nextState) )

    else if isHunkHeader raw then
        ( { state | inHunk = True }, Line HunkHeader "" raw (pathLanguage state) )

    else if not state.inHunk && String.startsWith "rename from " raw then
        fileHeaderKeepingPath state (cleanPath (String.dropLeft 12 raw)) raw

    else if not state.inHunk && String.startsWith "rename to " raw then
        fileHeader state (cleanPath (String.dropLeft 10 raw)) raw

    else if not state.inHunk && String.startsWith "copy from " raw then
        fileHeaderKeepingPath state (cleanPath (String.dropLeft 10 raw)) raw

    else if not state.inHunk && String.startsWith "copy to " raw then
        fileHeader state (cleanPath (String.dropLeft 8 raw)) raw

    else if not state.inHunk && String.startsWith "--- " raw then
        fileHeader state (cleanPath (String.dropLeft 4 raw)) raw

    else if not state.inHunk && String.startsWith "+++ " raw then
        fileHeader state (cleanPath (String.dropLeft 4 raw)) raw

    else if not state.inHunk && isFileHeader raw then
        ( state, Line FileHeader "" raw (pathLanguage state) )

    else if String.startsWith "\\ No newline at end of file" raw then
        ( state, Line Meta "" raw (pathLanguage state) )

    else if String.startsWith "+" raw then
        ( state, Line Addition "" raw (pathLanguage state) )

    else if String.startsWith "-" raw then
        ( state, Line Deletion "" raw (pathLanguage state) )

    else
        ( state, Line Context "" raw (pathLanguage state) )


fileHeaderKeepingPath : ParseState -> Maybe String -> String -> ( ParseState, Line )
fileHeaderKeepingPath state path raw =
    fileHeader state
        (case state.path of
            Just existing ->
                Just existing

            Nothing ->
                path
        )
        raw


fileHeader : ParseState -> Maybe String -> String -> ( ParseState, Line )
fileHeader state path raw =
    let
        nextState =
            { state | path = path, inHunk = False }
    in
    ( nextState, Line FileHeader "" raw (pathLanguage nextState) )


pathLanguage : ParseState -> Maybe Highlight.Language
pathLanguage state =
    case Maybe.andThen Highlight.language state.path of
        Just lang ->
            Just lang

        Nothing ->
            state.hint


isHunkHeader : String -> Bool
isHunkHeader raw =
    String.startsWith "@@" raw
        && (raw |> String.dropLeft 2 |> String.indexes "@@" |> List.isEmpty |> not)


isFileHeader : String -> Bool
isFileHeader raw =
    [ "index "
    , "old mode "
    , "new mode "
    , "new file mode "
    , "deleted file mode "
    , "similarity index "
    , "dissimilarity index "
    , "Binary files "
    , "GIT binary patch"
    ]
        |> List.any (\prefix -> String.startsWith prefix raw)


diffGitPath : String -> Maybe String
diffGitPath raw =
    raw
        |> String.indexes " b/"
        |> List.reverse
        |> List.head
        |> Maybe.map (\index -> String.dropLeft (index + 1) raw |> cleanPath)
        |> Maybe.withDefault Nothing


cleanPath : String -> Maybe String
cleanPath value =
    let
        withoutTimestamp =
            value |> String.split "\t" |> List.head |> Maybe.withDefault value |> String.trim

        unquoted =
            if String.startsWith "\"" withoutTimestamp && String.endsWith "\"" withoutTimestamp then
                withoutTimestamp |> String.dropLeft 1 |> String.dropRight 1

            else
                withoutTimestamp

        withoutPrefix =
            if String.startsWith "a/" unquoted || String.startsWith "b/" unquoted then
                String.dropLeft 2 unquoted

            else
                unquoted
    in
    if String.isEmpty withoutPrefix || withoutPrefix == "/dev/null" then
        Nothing

    else
        Just withoutPrefix


type alias RenderState =
    { language : Maybe Highlight.Language
    , oldState : Highlight.State
    , newState : Highlight.State
    }


renderLines : Bool -> List Line -> RenderState -> List (Html msg) -> List (Html msg)
renderLines allowHighlight lines state reversedHtml =
    case lines of
        [] ->
            List.reverse reversedHtml

        line :: rest ->
            let
                ( html, nextState ) =
                    renderLine allowHighlight line state
            in
            renderLines allowHighlight rest nextState (html :: reversedHtml)


renderLine : Bool -> Line -> RenderState -> ( Html msg, RenderState )
renderLine allowHighlight line state =
    case line.kind of
        FileHeader ->
            ( headerLine "line-file" line
            , RenderState line.language Highlight.initialState Highlight.initialState
            )

        HunkHeader ->
            ( headerLine "line-hunk" line
            , RenderState line.language Highlight.initialState Highlight.initialState
            )

        Meta ->
            ( headerLine "line-meta" line, state )

        Gap ->
            ( headerLine "line-gap" line
            , RenderState line.language Highlight.initialState Highlight.initialState
            )

        Addition ->
            let
                content =
                    String.dropLeft 1 line.text

                result =
                    lineTokens allowHighlight line.language state.newState content
            in
            ( codeLine "line-add" "+" line.number line.language result.tokens
            , { state | newState = Highlight.nextLine result.state }
            )

        Deletion ->
            let
                content =
                    String.dropLeft 1 line.text

                result =
                    lineTokens allowHighlight line.language state.oldState content
            in
            ( codeLine "line-del" "-" line.number line.language result.tokens
            , { state | oldState = Highlight.nextLine result.state }
            )

        Context ->
            let
                content =
                    if String.startsWith " " line.text then
                        String.dropLeft 1 line.text

                    else
                        line.text

                oldResult =
                    lineTokens allowHighlight line.language state.oldState content

                newResult =
                    lineTokens allowHighlight line.language state.newState content

                marker =
                    if String.startsWith " " line.text then
                        " "

                    else
                        ""
            in
            ( codeLine "line-ctx" marker line.number line.language newResult.tokens
            , { state
                | oldState = Highlight.nextLine oldResult.state
                , newState = Highlight.nextLine newResult.state
              }
            )


lineTokens : Bool -> Maybe Highlight.Language -> Highlight.State -> String -> Highlight.LineTokens
lineTokens allowHighlight maybeLanguage state content =
    case maybeLanguage of
        Just lang ->
            if allowHighlight then
                Highlight.tokenizeLine lang state content

            else
                Highlight.plainLine content

        Nothing ->
            Highlight.plainLine content


headerLine : String -> Line -> Html msg
headerLine className line =
    Html.div
        (lineAttributes className line.language)
        [ Html.code [ Attr.class "diff-content" ] [ Html.text line.text ] ]


codeLine : String -> String -> String -> Maybe Highlight.Language -> List Highlight.Token -> Html msg
codeLine className marker number lang tokens =
    Html.div
        (lineAttributes className lang)
        [ Html.code [ Attr.class "diff-content" ]
            (Html.span [ Attr.class "diff-sign" ] [ Html.text (marker ++ number) ] :: List.map Highlight.tokenToHtml tokens)
        ]


lineAttributes : String -> Maybe Highlight.Language -> List (Html.Attribute msg)
lineAttributes className lang =
    Attr.class ("diff-line " ++ className)
        :: Attr.style "white-space" "pre"
        :: (case lang of
                Just value ->
                    [ Attr.attribute "data-language" (Highlight.languageName value) ]

                Nothing ->
                    []
           )


sideLines : Side -> Maybe Highlight.Language -> Bool -> List String -> Highlight.State -> List (Html msg) -> List (Html msg)
sideLines whichSide lang allowHighlight lines state reversedHtml =
    case lines of
        [] ->
            List.reverse reversedHtml

        content :: rest ->
            let
                result =
                    lineTokens allowHighlight lang state content

                className =
                    case whichSide of
                        Old ->
                            "line-del diff-side-line"

                        New ->
                            "line-add diff-side-line"

                html =
                    Html.div (lineAttributes className lang)
                        [ Html.code [ Attr.class "diff-content" ]
                            (Html.span [ Attr.class "diff-sign diff-sign-generated" ] [] :: List.map Highlight.tokenToHtml result.tokens)
                        ]
            in
            sideLines whichSide lang allowHighlight rest (Highlight.nextLine result.state) (html :: reversedHtml)
