-module(nit_bounds_scroll_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("nitui/include/nit_elements.hrl").

scroll_stacks_children_with_flex_heights_test() ->
    Bounds = #bounds{width = 40, height = 5},
    Scroll = #scroll{id = scroll, children = [#text{height = 2}, tree(fill)]},
    ?assertEqual({ok, #bounds{y = 2, width = 40, height = 3}},
                 nit_bounds:find_element_bounds(Scroll, tree, Bounds)).

scroll_offsets_preserve_child_render_height_test_() ->
    [?_test(begin
        Bounds = #bounds{x = 3, y = 4, width = 40, height = 5},
        Scroll = #scroll{offset = Offset, children = [#text{height = 4}, tree(3)]},
        Expected = #bounds{x = 3, y = 8 - SafeOffset, width = 39, height = 3},
        ?assertEqual({ok, Expected}, nit_bounds:find_element_bounds(Scroll, tree, Bounds)),
        %% The scroll renderer lays the child out at full height even when clipped.
        Parent = self(),
        RenderChild = fun(Child, ChildBounds, Opts) ->
            case Child of
                #tree{} -> Parent ! {tree_bounds, ChildBounds};
                _ -> ok
            end,
            nit_element:render(Child, ChildBounds, Opts)
        end,
        nit_el_scroll:render(Scroll, Bounds, #{render_child => RenderChild}),
        receive
            {tree_bounds, RenderBounds} ->
                ?assertEqual(Expected#bounds.height, RenderBounds#bounds.height),
                ?assertEqual(Expected#bounds.width, RenderBounds#bounds.width)
        after 0 -> error(tree_not_rendered)
        end
    end) || {Offset, SafeOffset} <- [{-3, 0}, {0, 0}, {1, 1}, {2, 2}, {99, 2}]].

scroll_remeasures_wrapped_content_after_reserving_bar_test() ->
    Bounds = #bounds{width = 10, height = 5},
    Scroll = #scroll{offset = 99, children = [
        #text{wrap = true, content = <<"12345678901234567890">>}, tree(4)]},
    ?assertEqual({9, 7}, nit_el_scroll:content_size(Scroll, Bounds)),
    ?assertEqual({ok, #bounds{y = 1, width = 9, height = 4}},
                 nit_bounds:find_element_bounds(Scroll, tree, Bounds)).

nested_vbox_local_offsets_and_spacing_test() ->
    Bounds = #bounds{x = 2, y = 3, width = 40, height = 6},
    Scroll = #scroll{offset = 1, children = [#text{height = 2},
        #vbox{x = 1, y = 1, spacing = 1, children = [#text{height = 1}, tree(fill)]}]},
    %% Content measures 8 rows; the flex-containing vbox is then measured again
    %% against that content height, just as in the scroll renderer.
    ?assertEqual({ok, #bounds{x = 3, y = 7, width = 39, height = 5}},
                 nit_bounds:find_element_bounds(Scroll, tree, Bounds)).

scrollbar_thumb_follows_pointer_and_press_keeps_offset_test_() ->
    [?_test(begin
        MaxOffset = Total - Height,
        {0, Size} = nit_el_scroll:thumb(Height, Total, 0),
        Offsets = [nit_el_scroll:thumb_drag(Height, Total, 0, 0, Row)
                   || Row <- lists:seq(-2, Height + 2)],
        ?assertEqual(lists:sort(Offsets), Offsets),
        ?assertEqual({0, MaxOffset}, {hd(Offsets), lists:last(Offsets)}),
        %% Every thumb row the pointer drags to is drawn exactly there.
        [?assertEqual(Row, element(1, nit_el_scroll:thumb(Height, Total,
                          nit_el_scroll:thumb_drag(Height, Total, 0, 0, Row))))
         || Row <- lists:seq(0, Height - Size)],
        %% Pressing anywhere on the thumb grabs it without scrolling.
        [begin
             {Top, Size} = nit_el_scroll:thumb(Height, Total, Offset),
             [?assertEqual({Offset, Row - Top},
                           nit_el_scroll:thumb_press(Height, Total, Offset, Row))
              || Row <- lists:seq(Top, Top + Size - 1)]
         end || Offset <- lists:seq(0, MaxOffset)]
    end) || {Height, Total} <- [{2, 3}, {4, 8}, {5, 6}, {10, 12}, {10, 100}]].

scrollbar_track_press_centers_thumb_on_pointer_test() ->
    %% Four rows over eight lines: a two-row thumb with two spare track rows.
    ?assertEqual({2, 1}, nit_el_scroll:thumb_press(4, 8, 0, 2)),
    ?assertEqual({4, 1}, nit_el_scroll:thumb_press(4, 8, 0, 3)),
    ?assertEqual({0, 1}, nit_el_scroll:thumb_press(4, 8, 4, 0)),
    %% A one-row track has no room to move the thumb.
    ?assertEqual({1, 0}, nit_el_scroll:thumb_press(1, 3, 1, 0)).

scrollbar_press_and_drag_use_resolved_viewport_test() ->
    Bounds = #bounds{x = 3, y = 4, width = 6, height = 4},
    Lines = [#text{content = integer_to_binary(N)} || N <- lists:seq(1, 8)],
    Scroll = #scroll{id = scroll, children = Lines},
    %% The bar is the viewport's last column; rows are one-based.
    ?assertEqual(not_found, nit_el_scroll:scrollbar_press(Scroll, 8, 6, Bounds)),
    ?assertEqual(not_found, nit_el_scroll:scrollbar_press(Scroll, 9, 4, Bounds)),
    ?assertEqual(not_found, nit_el_scroll:scrollbar_press(Scroll, 9, 9, Bounds)),
    ?assertEqual(not_found, nit_el_scroll:scrollbar_press(
                                Scroll#scroll{show_scrollbar = false}, 9, 6, Bounds)),
    ?assertEqual(not_found, nit_el_scroll:scrollbar_press(
                                Scroll#scroll{children = tl(tl(tl(tl(Lines))))}, 9, 6, Bounds)),
    ?assertMatch({ok, #scroll{offset = 0}, 1}, nit_el_scroll:scrollbar_press(Scroll, 9, 6, Bounds)),
    {ok, Pressed, Grab} = nit_el_scroll:scrollbar_press(Scroll, 9, 7, Bounds),
    ?assertEqual({2, 1}, {Pressed#scroll.offset, Grab}),
    ?assertMatch(#scroll{offset = 4}, nit_el_scroll:scrollbar_drag(Pressed, Grab, 99, Bounds)),
    ?assertMatch(#scroll{offset = 0}, nit_el_scroll:scrollbar_drag(Pressed, Grab, 0, Bounds)).

tree(Height) ->
    #tree{id = tree, height = Height,
          nodes = [#tree_node{id = N} || N <- lists:seq(1, 30)]}.