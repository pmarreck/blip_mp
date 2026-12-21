port module Main exposing (Model, Msg, Status, main)

import Benchmark
import Browser
import Html exposing (Html, a, button, div, form, h2, input, label, option, p, select, span, text)
import Html.Attributes exposing (attribute, class, href, id, selected, type_, value)
import Html.Events exposing (onClick, onInput, onSubmit)
import Json.Decode as D


port calculate : { ticket : Int, left : String, right : String, op : Int } -> Cmd msg


port received : (D.Value -> msg) -> Sub msg


port navigate : (String -> msg) -> Sub msg


type alias Output =
    { decimal : String, bytes : List Int, prefix : Int }


type Status
    = Editing
    | Running
    | Failed String
    | Done Output


type alias Model =
    { series : Result D.Error (List Benchmark.Series)
    , fragment : String
    , left : String
    , right : String
    , op : Int
    , ticket : Int
    , status : Status
    }


type Msg
    = Left String
    | Right String
    | Op String
    | Submit
    | Example String Int String
    | Response D.Value
    | Navigate String


main : Program D.Value Model Msg
main =
    Browser.element
        { init = init
        , view = view
        , update = update
        , subscriptions = always (Sub.batch [ received Response, navigate Navigate ])
        }


init : D.Value -> ( Model, Cmd Msg )
init flags =
    run
        { series = D.decodeValue (D.field "series" Benchmark.decode) flags
        , fragment = D.decodeValue (D.field "fragment" D.string) flags |> Result.withDefault ""
        , left = "305419895"
        , right = "1"
        , op = 0
        , ticket = 0
        , status = Editing
        }


valid : String -> Bool
valid inputText =
    let
        digits : String
        digits =
            if String.startsWith "-" inputText || String.startsWith "+" inputText then
                String.dropLeft 1 inputText

            else
                inputText
    in
    not (String.isEmpty digits) && String.length digits <= 300 && String.all Char.isDigit digits


run : Model -> ( Model, Cmd Msg )
run m =
    let
        left : String
        left =
            String.trim m.left

        right : String
        right =
            String.trim m.right
    in
    if valid left && valid right then
        ( { m | status = Running, ticket = m.ticket + 1 }
        , calculate { ticket = m.ticket + 1, left = left, right = right, op = m.op }
        )

    else
        ( { m | status = Failed "Enter an integer with up to 300 digits." }, Cmd.none )


update : Msg -> Model -> ( Model, Cmd Msg )
update msg m =
    case msg of
        Left str ->
            ( { m | left = str, status = Editing }, Cmd.none )

        Right str ->
            ( { m | right = str, status = Editing }, Cmd.none )

        Op str ->
            ( { m | op = String.toInt str |> Maybe.withDefault 0, status = Editing }, Cmd.none )

        Navigate hash ->
            ( { m | fragment = hash }, Cmd.none )

        Submit ->
            run m

        Example x op y ->
            run { m | left = x, right = y, op = op }

        Response payload ->
            case D.decodeValue (D.field "ticket" D.int) payload of
                Ok ticket ->
                    if ticket == m.ticket && m.status == Running then
                        ( { m | status = reply payload }, Cmd.none )

                    else
                        ( m, Cmd.none )

                Err _ ->
                    ( { m | status = Failed "Missing calculation ID." }, Cmd.none )



-- @big_o {"function":"Main.reply","id":"reply","n":"output bytes","work":"decoded elements","model":"O(n)"}


reply : D.Value -> Status
reply payload =
    case
        D.decodeValue
            (D.oneOf
                [ D.map Failed (D.field "error" D.string)
                , D.map Done (D.map3 Output (D.field "decimal" D.string) (D.field "bytes" (D.list D.int)) (D.field "prefix" D.int))
                ]
            )
            payload
    of
        Ok status ->
            status

        Err _ ->
            Failed "The calculation returned unreadable data."


byte : Int -> Int -> Int -> Html Msg
byte prefix i n =
    let
        hex : Int -> String
        hex v =
            String.slice v (v + 1) "0123456789ABCDEF"
    in
    span
        [ class
            (if i < prefix then
                "prefix"

             else
                "payload"
            )
        ]
        [ text (hex (n // 16) ++ hex (modBy 16 n)) ]



-- @big_o {"function":"Main.output","id":"output","n":"encoded bytes","work":"byte labels","model":"O(n)"}


output : Status -> Html Msg
output status =
    case status of
        Editing ->
            p [] [ text "Calculate to see the new result." ]

        Running ->
            p [] [ text "Calculating…" ]

        Failed problem ->
            p [ class "error" ] [ text problem ]

        Done result ->
            div []
                [ div [ class "decimal" ] [ text result.decimal ]
                , div [ class "bytes" ] (List.indexedMap (byte result.prefix) result.bytes)
                , p []
                    [ text
                        (if result.prefix == 0 then
                            "1 immediate byte · no separate prefix"

                         else
                            String.fromInt result.prefix ++ " prefix + " ++ String.fromInt (List.length result.bytes - result.prefix) ++ " payload bytes · little-endian hex"
                        )
                    ]
                ]



-- @big_o {"function":"Main.view","id":"page","n":"samples and result bytes","work":"rendered nodes","model":"O(n)"}


view : Model -> Html Msg
view m =
    div []
        [ case m.series of
            Ok series ->
                Benchmark.view series m.fragment

            Err _ ->
                p [ id "benchmarks" ] [ text "Benchmark data unavailable. ", a [ href "https://github.com/pmarreck/blip_mp/tree/yolo/docs/benchmarks" ] [ text "Open the records ↗" ] ]
        , div [ id "calculator", class "panel lab" ]
            [ div [] [ h2 [] [ text "Byte calculator" ], p [] [ text "Try signed integers up to 300 digits. The Zig byte kernels run locally in WebAssembly." ] ]
            , form [ onSubmit Submit ]
                [ label [] [ text "First integer", input [ value m.left, onInput Left ] [] ]
                , label [] [ text "Operation", select [ onInput Op ] (List.indexedMap (\i name -> option [ value (String.fromInt i), selected (i == m.op) ] [ text name ]) [ "+ Add", "− Subtract", "× Multiply" ]) ]
                , label [] [ text "Second integer", input [ value m.right, onInput Right ] [] ]
                , button [ class "primary", type_ "submit" ] [ text "Calculate →" ]
                ]
            , div [ class "examples" ]
                [ button [ onClick (Example "127" 0 "1") ] [ text "127 + 1" ]
                , button [ onClick (Example "0" 1 "129") ] [ text "0 − 129" ]
                , button [ onClick (Example "18446744073709551615" 2 "18446744073709551615") ] [ text "Square (2⁶⁴ − 1)" ]
                , button [ onClick (Example "305419895" 0 "1") ] [ text "Reset" ]
                ]
            , div [ class "output", attribute "aria-live" "polite" ] [ span [ class "eyebrow" ] [ text "Result" ], output m.status ]
            ]
        ]
