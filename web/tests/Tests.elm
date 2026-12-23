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
        , test "December 2026 audit deep links restore every primary and secondary tab" <|
            \_ ->
                Expect.all
                    [ \_ -> Expect.equal ( "small-i64", 4 ) (destination "#benchmarks/small-i64/4")
                    , \_ -> Expect.equal ( "mul-c", 4 ) (destination "#benchmarks/mul-c/4")
                    , \_ -> Expect.equal ( "wire-limbs", 1 ) (destination "#benchmarks/wire-limbs/1")
                    , \_ -> Expect.equal ( "wire", 14 ) (destination "#benchmarks/wire/14")
                    , \_ -> Expect.equal ( "mul-edge", 4 ) (destination "#benchmarks/mul-edge/4")
                    , \_ -> Expect.equal ( "inv", 0 ) (destination "#benchmarks/inv/0")
                    , \_ -> Expect.equal ( "div-wire", 1 ) (destination "#benchmarks/div-wire/1")
                    ]
                    ()
        , test "Unknown destination defaults to the verified small-i64 signed32 win" <|
            \_ -> Expect.equal ( "small-i64", 4 ) (destination "#benchmarks/missing/-1")
        , test "A missing process spread or CPU ratio cannot decode" <|
            \_ ->
                case D.decodeString decode """[{"key":"small-i64","name":"Small i64","dimension":"Cohort","competitor":"GMP (asm)","note":"","source":"report","meta":"cd7de1b","linear":true,"primary":true,"points":[{"size":1,"label":"1-127","blip":4.5,"gmp":7.7,"ratio":0.58,"verdict":"UNBASELINED"}]}]""" of
                    Err _ ->
                        Expect.pass

                    Ok _ ->
                        Expect.fail "Accepted incomplete data"
        ]
