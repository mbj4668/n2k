%% Decode each test/*.csv file and compare the pretty-printed output
%% with test/<file>.csv.expect.
%%
%% If CUSTOM_DIR is set (see README.md), the Makefile passes
%% -n2k_custom_test_dir $(CUSTOM_DIR)/test, and the *.csv files in that
%% directory are tested as well.  Use this for tests of custom PGNs.
%%
%% This is the same thing as `n2k convert -q --infmt csv <file>`, but
%% runs all files in one VM.
%%
%% Run with: make eunit t=n2k_csv_files_tests
%%
%% To regenerate an expect file, after 'make test-build-erl':
%%   erl -noshell -pa ebin -pa test -eval \
%%     'file:write_file("test/F.csv.expect",
%%        n2k_csv_files_tests:convert("test/F.csv")), halt().'
%%
%% Don't use bin/n2k for this; it is built with the MANUFACTURER_CODES
%% from system-config.mk, which may not include all manufacturers.

-module(n2k_csv_files_tests).
-include_lib("eunit/include/eunit.hrl").

%% used to regenerate the expect files
-export([convert/1]).

csv_files_test_() ->
    Dir = filename:dirname(code:which(?MODULE)),
    tests(Dir, "").

custom_csv_files_test_() ->
    case init:get_argument(n2k_custom_test_dir) of
        {ok, [[Dir]]} ->
            tests(Dir, "custom/");
        _ ->
            []
    end.

tests(Dir, Prefix) ->
    Files = lists:sort(filelib:wildcard(filename:join(Dir, "*.csv"))),
    [{Prefix ++ filename:basename(F), fun() -> check(F) end} || F <- Files].

check(CsvFile) ->
    {ok, Expect} = file:read_file(CsvFile ++ ".expect"),
    Got = convert(CsvFile),
    case Got == Expect of
        true ->
            ok;
        false ->
            {LineNo, E, G} =
                first_diff(
                    binary:split(Expect, <<"\n">>, [global]),
                    binary:split(Got, <<"\n">>, [global]),
                    1
                ),
            io:format(
                user,
                "\n~s.expect:~w differs\n  expected: ~s\n  got:      ~s\n",
                [filename:basename(CsvFile), LineNo, E, G]
            ),
            error({output_differs, filename:basename(CsvFile), LineNo})
    end.

first_diff([L | Es], [L | Gs], N) -> first_diff(Es, Gs, N + 1);
first_diff([E | _], [G | _], N) -> {N, E, G};
first_diff([E | _], [], N) -> {N, E, "<eof>"};
first_diff([], [G | _], N) -> {N, "<eof>", G}.

%% Mirrors the 'pretty' output format in n2k_script:do_convert/11.
%% Decode errors are written to stderr there, so they are not part of
%% the expected output.
convert(CsvFile) ->
    {_, Acc} =
        n2k_csv:read_csv_file(
            CsvFile,
            fun(Frame, {State0, Acc0}) ->
                case n2k:decode_nmea(Frame, State0) of
                    {true, Message, State1} ->
                        {State1, [n2k:fmt_nmea_message(Message, false) | Acc0]};
                    {false, State1} ->
                        {State1, Acc0};
                    {error, _Error, State1} ->
                        {State1, Acc0}
                end
            end,
            {n2k:decode_nmea_init(), []}
        ),
    iolist_to_binary(lists:reverse(Acc)).
