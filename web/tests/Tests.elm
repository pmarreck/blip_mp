module Tests exposing (suite)

import Benchmark exposing (decode, destination)
import Expect
import Json.Decode as D
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Published comparisons"
        [ test "A copied chart URL restores the size" <|
            \_ -> Expect.equal ( "fft", 7 ) (destination "#benchmarks/fft/7")
        , test "Resident multiplication and inverse deep links restore the tab and size" <|
            \_ ->
                Expect.all
                    [ \_ -> Expect.equal ( "wire", 14 ) (destination "#benchmarks/wire/14")
                    , \_ -> Expect.equal ( "inv", 0 ) (destination "#benchmarks/inv/0")
                    , \_ -> Expect.equal ( "div-wire", 1 ) (destination "#benchmarks/div-wire/1")
                    ]
                    ()
        , test "Unknown destination defaults to the headline portable C GMP win" <|
            \_ -> Expect.equal ( "mul-c", 4 ) (destination "#benchmarks/missing/-1")
        , test "A missing CPU ratio cannot become a win" <|
            \_ ->
                case D.decodeString decode """[{"key":"mul-c","name":"vs C GMP","dimension":"Operand","competitor":"GMP (C)","note":"","source":"report","date":"December 2026","primary":true,"points":[{"size":8,"blip":14,"gmp":10,"verdict":"UNBASELINED"}]}]""" of
                    Err _ ->
                        Expect.pass

                    Ok _ ->
                        Expect.fail "Accepted incomplete data"
        ]
