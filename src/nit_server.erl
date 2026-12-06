%%%-------------------------------------------------------------------
%%% NitUI UI Server
%%%-------------------------------------------------------------------
-module(nit_server).
-moduledoc """
NitUI UI Server. Core TUI event loop and rendering.

This module handles all the TUI machinery:

- Input event handling (keyboard, mouse)
- Focus management
- Rendering
- Modal overlays

Users implement a `nit_callback` module with:

- `init(Arg) -> {ok, State} | {ok, State, Tree}`
- `view(State) -> Tree`
- `handle_event(Event, State) -> {noreply, State} | {stop, Reason, State}`
""".

-behaviour(gen_server).

-include("nit_elements.hrl").

%% API
-export([start_link/1, start_link/2, start_link/3, stop/1]).
-export([update/2, get_state/1, set_modal/2, close_modal/1]).
-export([send_event/2]).

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-ifdef(TEST).
%% Exercise rebuilds and input routing without starting a terminal or
%% duplicating this module's private state record in tests.
-export([rebuild_for_test/4, input_for_test/5, input_sequence_for_test/5,
         input_sequence_for_test/6]).
-endif.

-record(fullscreen, {
    id :: term(),
    tree :: term(),
    focused_container :: term(),
    focused_child :: term(),
    container_ids :: [term()]
}).

%% Focus tracking for elements inside an active #modal{} overlay.
%% Mirrors the focused_container/focused_child/container_ids triple on
%% #nit_state but scoped to the modal subtree.
-record(modal_focus, {
    container :: term(),
    child :: term(),
    container_ids :: [term()]
}).

-record(nit_state, {
    callback :: module(),          %% User callback module
    user_state :: term(),          %% User's state (typically a map)
    tree :: term(),                %% Current element tree
    bounds :: #bounds{},           %% Screen bounds
    focused_container :: term(),   %% Currently focused container (Tab navigation)
    focused_child :: term(),       %% Currently focused child within container (Arrow navigation)
    container_ids :: [term()],     %% List of container IDs (for Tab)
    modal :: undefined | term(),   %% Current modal overlay
    modal_focus = undefined :: undefined | #modal_focus{},  %% Focus inside modal subtree
    debug_event :: undefined | term(),  %% Last unhandled event for debug display
    nav_stack = [] :: [nav_entry()],    %% Navigation stack for push/pop
    prev_screen :: undefined | nit_screen:screen(),  %% Previous screen for diff rendering
    mounted_ids = #{} :: #{term() => tuple()},  %% Currently mounted elements {Id => Element}
    %% Cursor blink state
    cursor_visible = true :: boolean(),   %% Whether cursor is currently visible
    cursor_timer = undefined :: undefined | reference(),  %% Timer ref for cursor blink
    %% Periodic refresh timer for live updates
    refresh_timer = undefined :: undefined | reference(),  %% Timer ref for periodic refresh
    text_view_drag = undefined :: undefined | {main | modal, term(), term()},
    %% Survives view rebuilds so periodic refreshes do not end a thumb drag.
    scrollbar_drag = undefined :: undefined | {main | modal, term(), non_neg_integer()},
    text_view_paste = false :: boolean(),
    clipboard_copy = fun nit_clipboard:copy/1 :: fun((binary()) -> term()),
    fullscreen = undefined :: undefined | #fullscreen{}
}).

%% Entry in the navigation stack - stores everything needed to restore a view
-record(nav_entry, {
    callback :: module(),
    user_state :: term(),
    tree :: term(),
    focused_container :: term(),
    focused_child :: term(),
    container_ids :: [term()]
}).
-type nav_entry() :: #nav_entry{}.

%%====================================================================
%% API
%%====================================================================

-doc "Start an unnamed UI server, calling `Module:init(#{})`.".
-spec start_link(module()) -> {ok, pid()} | {error, term()}.
start_link(CallbackModule) ->
    start_link(CallbackModule, #{}).

-doc "Start an unnamed UI server, calling `Module:init(InitArg)`.".
-spec start_link(module(), term()) -> {ok, pid()} | {error, term()}.
start_link(CallbackModule, InitArg) ->
    gen_server:start_link(?MODULE, {undefined, CallbackModule, InitArg}, []).

-doc "Start a registered UI server. `Name` is `{local, Atom}` or `{global, Term}`.".
-spec start_link({local, atom()} | {global, term()}, module(), term()) -> {ok, pid()} | {error, term()}.
start_link(Name, CallbackModule, InitArg) ->
    gen_server:start_link(Name, ?MODULE, {Name, CallbackModule, InitArg}, []).

-doc "Stop the UI server. Terminal cleanup runs from `terminate/2`.".
-spec stop(pid() | atom()) -> ok.
stop(Server) ->
    gen_server:stop(Server).

-doc """
Apply `UpdateFun` to the user state inside the UI process and re-render.

Asynchronous. Widget state is merged from the previous tree, so selections
and scroll offsets survive the rebuild.
""".
-spec update(pid() | atom(), fun((term()) -> term())) -> ok.
update(Server, UpdateFun) ->
    gen_server:cast(Server, {update, UpdateFun}).

-doc "Return the current user state.".
-spec get_state(pid() | atom()) -> term().
get_state(Server) ->
    gen_server:call(Server, get_state).

-doc """
Show an element record as a modal overlay, replacing any active modal.

Asynchronous.
""".
-spec set_modal(pid() | atom(), term()) -> ok.
set_modal(Server, Modal) ->
    gen_server:cast(Server, {set_modal, Modal}).

-doc "Close the active modal. Asynchronous; a no-op when none is active.".
-spec close_modal(pid() | atom()) -> ok.
close_modal(Server) ->
    gen_server:cast(Server, close_modal).

-doc """
Deliver an event as if it came from user input.

The callback receives it wrapped as `{event, Event}`, and may return any
`t:nit_callback:handle_event_result/0`.
""".
-spec send_event(pid() | atom(), term()) -> ok.
send_event(Server, Event) ->
    gen_server:cast(Server, {send_event, Event}).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init({_Name, CallbackModule, InitArg}) ->
    %% Note: nit_tty and nit_input are started by nitui application,
    %% which must be a dependency. OTP ensures dependencies are fully
    %% started before this application starts.
    %% Register this process as the input target
    nit_input:set_target(self()),
    %% Register for terminal resize events
    nit_tty:set_resize_target(self()),
    %% Get terminal size
    Bounds = case nit_tty:get_size() of
        {ok, {Cols, Rows}} -> #bounds{width = Cols, height = Rows};
        _ -> #bounds{width = 80, height = 24}
    end,
    %% Initialize user state and focus
    {UserState, Tree, ContainerIds, FocusedContainer, FocusedChild} =
        nit_engine:init_focus_state(CallbackModule, InitArg),
    %% Start periodic refresh timer (every 1 second)
    RefreshTimer = erlang:send_after(1000, self(), refresh_tick),
    %% Initial render
    PreparedTree = nit_engine:prepare_tree(Tree, Bounds),
    nit_tty:clear(),
    render_tree(PreparedTree, Bounds, FocusedContainer, FocusedChild),
    {ok, #nit_state{
        callback = CallbackModule,
        user_state = UserState,
        tree = PreparedTree,
        bounds = Bounds,
        focused_container = FocusedContainer,
        focused_child = FocusedChild,
        container_ids = ContainerIds,
        modal = undefined,
        refresh_timer = RefreshTimer
    }}.

handle_call(get_state, _From, State = #nit_state{user_state = UserState}) ->
    {reply, UserState, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({update, UpdateFun}, State) ->
    {noreply, NewState} = do_update(UpdateFun, State),
    {noreply, NewState};
handle_cast({set_modal, Modal}, State) ->
    NewState = activate_modal(State, Modal),
    FinalState = render_diff(NewState),
    {noreply, FinalState};
handle_cast(close_modal, State) ->
    NewState = deactivate_modal(State),
    FinalState = render_diff(NewState),
    {noreply, FinalState};
handle_cast({send_event, Event}, State) ->
    forward_event(Event, State);
handle_cast(_Msg, State) ->
    {noreply, State}.

%% Handle input events from nit_input
handle_info({input, Event}, State) ->
    route_input(Event, State);

%% Handle terminal resize
handle_info({resize, Cols, Rows}, State) ->
    %% Reconcile current selections against the new active render bounds.
    NewBounds = #bounds{width = Cols, height = Rows},
    NewState = prepare_render_state(State#nit_state{bounds = NewBounds,
                                                   text_view_drag = undefined,
                                                   scrollbar_drag = undefined,
                                                   prev_screen = undefined}, resize),
    nit_tty:clear(),
    {noreply, render_diff(NewState)};

%% Handle cursor blink timer
handle_info(cursor_blink, State = #nit_state{cursor_visible = Visible, cursor_timer = _Timer}) ->
    NewVisible = not Visible,
    NewTimer = erlang:send_after(500, self(), cursor_blink),
    NewState = State#nit_state{cursor_visible = NewVisible, cursor_timer = NewTimer},
    FinalState = render_diff(NewState),
    {noreply, FinalState};

%% Handle periodic refresh timer for live updates
handle_info(refresh_tick, State = #nit_state{callback = Cb, user_state = US, tree = OldTree}) ->
    %% Notify the callback module of periodic tick
    NewUS = case erlang:function_exported(Cb, handle_event, 2) of
        true ->
            case safe_callback_tick(Cb, US) of
                {noreply, S} -> S;
                _ -> US
            end;
        false -> US
    end,
    %% Re-render with updated state, preserving widget state from the active tree.
    NewState = rebuild_view_state(NewUS, State, OldTree),
    FinalState = render_diff(NewState),
    %% Schedule next refresh
    NewTimer = erlang:send_after(1000, self(), refresh_tick),
    {noreply, FinalState#nit_state{refresh_timer = NewTimer}};

%% Ignore raw signal messages (e.g., sigwinch delivered by the BEAM runtime)
handle_info(sigwinch, State) ->
    {noreply, State};
handle_info({_Ref, {signal, sigwinch}}, State) ->
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #nit_state{cursor_timer = CursorTimer, refresh_timer = RefreshTimer}) ->
    maybe_cancel_timer(CursorTimer),
    maybe_cancel_timer(RefreshTimer),
    %% Cleanup terminal state (disable mouse, show cursor, exit alt screen)
    %% Ignore errors in case nit_tty is already stopped.
    try nit_tty:cleanup()
    catch _:_ -> ok
    end,
    ok.

safe_callback_tick(Cb, UserState) ->
    try Cb:handle_event(tick, UserState)
    catch _:_ -> error
    end.

%%====================================================================
%% Internal: Modal focus helpers
%%====================================================================
%%
%% When a #modal{} is active, focus navigation and input routing target
%% the modal subtree rather than the main view tree. `modal_focus` on
%% #nit_state tracks the modal's own {container, child, container_ids}
%% triple; `activate_modal/2` initialises it from the modal's contents
%% and `deactivate_modal/1` clears it when the modal closes.

%% Set/update the active modal, picking an initial focus inside it.
activate_modal(State, Modal) ->
    State#nit_state{modal = Modal, modal_focus = init_modal_focus(Modal),
                    text_view_drag = undefined, scrollbar_drag = undefined}.

%% Clear the active modal and its focus tracking.
deactivate_modal(State) ->
    State#nit_state{modal = undefined, modal_focus = undefined, text_view_drag = undefined,
                    scrollbar_drag = undefined}.

init_modal_focus(undefined) ->
    undefined;
init_modal_focus(Modal) ->
    ContainerIds = nit_focus:collect_containers(Modal),
    Container = case ContainerIds of [First | _] -> First; [] -> undefined end,
    ChildIds = nit_focus:collect_children(Modal, Container),
    Child = case ChildIds of
        [FirstChild | _] -> FirstChild;
        [] ->
            %% No focusable child under a container - try the modal's own
            %% direct children (buttons/inputs sitting in a vbox/hbox).
            case nit_focus:collect_children(#box{children = modal_children(Modal)}, undefined) of
                [F | _] -> F;
                [] -> undefined
            end
    end,
    #modal_focus{container = Container, child = Child, container_ids = ContainerIds}.

modal_children(#modal{children = Children}) -> Children;
modal_children(_) -> [].

%% Return {Tree, Container, Child, ContainerIds, Where} for the active
%% focus target. Where is `modal` when a modal is active, `main` otherwise.
active_focus(#nit_state{modal = undefined, tree = Tree,
                        focused_container = FC, focused_child = Ch,
                        container_ids = Ids}) ->
    {Tree, FC, Ch, Ids, main};
active_focus(#nit_state{modal = Modal, modal_focus = undefined} = State) ->
    active_focus(State#nit_state{modal_focus = init_modal_focus(Modal)});
active_focus(#nit_state{modal = Modal,
                        modal_focus = #modal_focus{container = FC, child = Ch,
                                                   container_ids = Ids}}) ->
    {Modal, FC, Ch, Ids, modal}.

%% Write {Tree, Container, Child, ContainerIds} back into the right slot.
set_active(main, State, Tree, FC, Ch, Ids) ->
    State#nit_state{tree = Tree,
                    focused_container = FC,
                    focused_child = Ch,
                    container_ids = Ids};
set_active(modal, State, Modal, FC, Ch, Ids) ->
    State#nit_state{modal = Modal,
                    modal_focus = #modal_focus{container = FC, child = Ch,
                                               container_ids = Ids}}.

%% Write back just the tree (modal subtree updates after input edits).
set_active_tree(main, State, Tree) ->
    State#nit_state{tree = Tree};
set_active_tree(modal, State, Modal) ->
    State#nit_state{modal = Modal}.

%% Write back just the focused child within the active focus root.
set_active_child(main, State, Ch) ->
    State#nit_state{focused_child = Ch};
set_active_child(modal, State = #nit_state{modal_focus = MF}, Ch) ->
    State#nit_state{modal_focus = MF#modal_focus{child = Ch}}.

%%====================================================================
%% Internal: Input handling
%%====================================================================

%% Keep viewer interactions native. In particular, never rebuild the application
%% view in response to cursor movement, selection, wheel scrolling or copying.
route_input({ctrl, $c} = Event, State) ->
    handle_input(Event, State#nit_state{text_view_drag = undefined, scrollbar_drag = undefined,
                                        text_view_paste = false});
route_input({paste, 'end'}, State) ->
    {noreply, State#nit_state{text_view_paste = false}};
route_input(_Event, State = #nit_state{text_view_paste = true}) ->
    {noreply, State};
route_input({paste, start}, State) ->
    {Tree, FC, Ch, _Ids, _Where} = active_focus(State),
    IsViewer = is_record(nit_focus:text_view_target(Tree, FC, Ch), text_view),
    {noreply, State#nit_state{text_view_paste = IsViewer, text_view_drag = undefined,
                              scrollbar_drag = undefined}};
route_input({mouse, motion, left, _Col, Row}, State = #nit_state{scrollbar_drag = Capture})
        when Capture =/= undefined ->
    scrollbar_drag(Row, State);
route_input({mouse, motion, left, Col, Row}, State = #nit_state{text_view_drag = Capture})
        when Capture =/= undefined ->
    text_view_drag(drag, Col, Row, State);
route_input({mouse, release, _Button, Col, Row}, State) ->
    text_view_drag(release, Col, Row, State#nit_state{scrollbar_drag = undefined});
route_input({mouse, click, left, Col, Row} = Event, State0) ->
    State = State0#nit_state{text_view_drag = undefined, scrollbar_drag = undefined},
    {Tree, OldFC, OldCh, Ids, Where} = active_focus(State),
    case nit_hit:find_at(Tree, Col, Row, State#nit_state.bounds) of
        {text_view, Id} ->
            View = nit_focus:find_element(Tree, Id),
            case View#text_view.focusable of
                true ->
                    FC = nit_engine:focus_container_for(Tree, Id),
                    Focused = set_active(Where, State, Tree, FC, Id, Ids),
                    {noreply, Pressed} = text_view_press(View, Col, Row, update_cursor_timer(Focused)),
                    case {OldFC, OldCh} =:= {FC, Id} of
                        true -> {noreply, Pressed};
                        false -> {noreply, render_diff(Pressed)}
                    end;
                false ->
                    case text_view_scrollbar_press(View, Col, Row, State) of
                        not_found -> {noreply, State};
                        Pressed -> Pressed
                    end
            end;
        {scrollbar, Id} -> scrollbar_press(Id, Col, Row, State);
        _ -> handle_input(Event, State)
    end;
route_input({mouse, scroll, Dir, Col, Row} = Event, State) when Dir =:= up; Dir =:= down ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    Bounds = State#nit_state.bounds,
    case nit_hit:find_at(Tree, Col, Row, Bounds) of
        {text_view, Id} ->
            View = nit_focus:find_element(Tree, Id),
            {ok, Resolved} = nit_bounds:find_element_bounds(Tree, Id, Bounds),
            NewView = nit_el_text_view:scroll(View, Dir, 1, Resolved),
            render_text_view(Where, Tree, NewView, State);
        _ when Where =:= modal ->
            %% Scope the isolation fix to viewers; retain other widget policies.
            case nit_focus:visible_text_views(Tree) =/= [] orelse
                 background_text_view_hit(State, Col, Row, Bounds) of
                true -> {noreply, State};
                false -> handle_input(Event, State)
            end;
        _ -> handle_input(Event, State)
    end;
route_input({mouse, _, _, _, _} = Event, State) ->
    handle_input(Event, State);
route_input(Event, State0) ->
    State = State0#nit_state{text_view_drag = undefined, scrollbar_drag = undefined},
    {Tree, FC, Ch, _Ids, Where} = active_focus(State),
    case nit_focus:text_view_target(Tree, FC, Ch) of
        #text_view{} = View -> route_text_view_key(Event, View, Where, Tree, State);
        _ -> route_without_text_view(Event, State)
    end.

route_without_text_view({ctrl, $a} = Event, State = #nit_state{modal = Modal})
        when Modal =/= undefined ->
    case focused_input_id(State) =:= undefined andalso
         nit_focus:visible_text_views(State#nit_state.tree) =/= [] of
        true -> {noreply, State};
        false -> handle_input(Event, State)
    end;
route_without_text_view(Event, State) -> handle_input(Event, State).

background_text_view_hit(State, Col, Row, Bounds) ->
    case nit_hit:find_at(State#nit_state.tree, Col, Row, Bounds) of
        {text_view, _} -> true;
        _ -> false
    end.

route_text_view_key({char, $y}, View, Where, Tree, State) ->
    copy_text_view(View, selection, Where, Tree, State);
route_text_view_key({char, $Y}, View, Where, Tree, State) ->
    copy_text_view(View, all, Where, Tree, State);
route_text_view_key({char, $q} = Event, _View, _Where, _Tree, State) ->
    forward_event(Event, State);
route_text_view_key({ctrl, $a} = Event, View, Where, Tree, State) ->
    text_view_key(Event, View, Where, Tree, State);
route_text_view_key({key, {shift, Dir}} = Event, View, Where, Tree, State) ->
    case text_view_navigation(Dir) of
        true -> text_view_key(Event, View, Where, Tree, State);
        false -> handle_input(Event, State)
    end;
route_text_view_key({key, Dir} = Event, View, Where, Tree, State) ->
    case text_view_navigation(Dir) of
        true -> text_view_key(Event, View, Where, Tree, State);
        false -> handle_input(Event, State)
    end;
route_text_view_key({char, _}, _View, modal, _Tree, State) -> {noreply, State};
route_text_view_key({char, _} = Event, _View, main, _Tree, State) ->
    %% Read-only is not an input field: preserve application shortcuts such as
    %% Refresh and Help. Bracketed paste is discarded before reaching here.
    forward_event(Event, State);
route_text_view_key({paste, _}, _View, _Where, _Tree, State) -> {noreply, State};
route_text_view_key({ctrl, C}, _View, _Where, _Tree, State) when C =/= $c -> {noreply, State};
route_text_view_key(Event, _View, _Where, _Tree, State)
        when Event =:= enter; Event =:= backspace; Event =:= delete -> {noreply, State};
route_text_view_key(Event, _View, _Where, _Tree, State) -> handle_input(Event, State).

text_view_navigation(Dir) ->
    lists:member(Dir, [left, right, up, down, home, 'end', page_up, page_down]).

text_view_key(Event, #text_view{id = Id}, Where, Tree, State) ->
    case nit_engine:text_view_key(Tree, Id, Event, State#nit_state.bounds) of
        {ok, NewTree} ->
            NewView = nit_focus:find_element(NewTree, Id),
            render_text_view(Where, Tree, NewView, State);
        false -> {noreply, State}
    end.

copy_text_view(View, Mode, Where, Tree, State = #nit_state{clipboard_copy = Copy}) ->
    Result = case nit_el_text_view:copy_text(View, Mode) of
        {ok, Text} -> Copy(Text);
        Error -> Error
    end,
    render_text_view(Where, Tree, View#text_view{copy_status = Result}, State).

text_view_press(View, Col, Row, State) ->
    case text_view_scrollbar_press(View, Col, Row, State) of
        not_found -> text_view_content_press(View, Col, Row, State);
        Pressed -> Pressed
    end.

text_view_scrollbar_press(View = #text_view{id = Id}, Col, Row, State) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    {ok, Resolved} = nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds),
    case nit_el_text_view:scrollbar_press(View, Col, Row, Resolved) of
        {ok, Scrolled, Grab} ->
            render_text_view(Where, Tree, Scrolled,
                             State#nit_state{scrollbar_drag = {Where, Id, Grab}});
        not_found -> not_found
    end.

text_view_content_press(View = #text_view{id = Id}, Col, Row, State) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    {ok, Resolved} = nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds),
    case nit_el_text_view:hit_action(View, Col, Row, Resolved) of
        text ->
            %% Clear a previous anchor before hit testing: toolbar padding and
            %% scrollbar presses must not turn an old selection into a drag.
            Pressed = nit_el_text_view:mouse(View#text_view{selection_anchor = undefined},
                                              press, Col, Row, Resolved),
            case Pressed#text_view.selection_anchor of
                undefined -> render_text_view(Where, Tree, View, State);
                _ ->
                    Capture = {Where, Id, View#text_view.content},
                    render_text_view(Where, Tree, Pressed,
                                     State#nit_state{text_view_drag = Capture})
            end;
        Mode -> copy_text_view(View, Mode, Where, Tree, State)
    end.

text_view_drag(Phase, Col, Row, State) ->
    {Tree, FC, Ch, _Ids, Where} = active_focus(State),
    case {State#nit_state.text_view_drag, nit_focus:text_view_target(Tree, FC, Ch)} of
        {{Where, Id, Content}, #text_view{id = Id, content = Content} = View} ->
            case nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds) of
                {ok, Resolved} ->
                    NewView = nit_el_text_view:mouse(View, Phase, Col, Row, Resolved),
                    Capture = case Phase of release -> undefined; drag -> State#nit_state.text_view_drag end,
                    render_text_view(Where, Tree, NewView, State#nit_state{text_view_drag = Capture});
                not_found -> {noreply, State#nit_state{text_view_drag = undefined}}
            end;
        _ -> {noreply, State#nit_state{text_view_drag = undefined}}
    end.

%% Focusable scroll containers take focus from a scrollbar press like any other click.
scrollbar_press(Id, Col, Row, State) ->
    {Tree, _FC, _Ch, Ids, Where} = active_focus(State),
    Scroll = nit_focus:find_element(Tree, Id),
    case nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds) of
        {ok, Resolved} ->
            case nit_el_scroll:scrollbar_press(Scroll, Col, Row, Resolved) of
                {ok, NewScroll, Grab} ->
                    NewTree = nit_tree:update(Tree, Id, NewScroll),
                    Pressed = case Scroll#scroll.focusable of
                        true ->
                            FC = nit_engine:focus_container_for(Tree, Id),
                            update_cursor_timer(set_active(Where, State, NewTree, FC, Id, Ids));
                        false ->
                            set_active_tree(Where, State, NewTree)
                    end,
                    {noreply, render_diff(Pressed#nit_state{scrollbar_drag = {Where, Id, Grab}})};
                not_found -> {noreply, State}
            end;
        not_found -> {noreply, State}
    end.

scrollbar_drag(Row, State = #nit_state{scrollbar_drag = {Where, Id, Grab}}) ->
    {Tree, _FC, _Ch, _Ids, Active} = active_focus(State),
    Element = nit_focus:find_element(Tree, Id),
    Dragged = case Active =:= Where andalso
                   nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds) of
        {ok, Resolved} when is_record(Element, scroll) ->
            nit_el_scroll:scrollbar_drag(Element, Grab, Row, Resolved);
        {ok, Resolved} when is_record(Element, text_view) ->
            nit_el_text_view:scrollbar_drag(Element, Grab, Row, Resolved);
        _ -> cancel
    end,
    case Dragged of
        cancel -> {noreply, State#nit_state{scrollbar_drag = undefined}};
        Element -> {noreply, State};
        #scroll{} ->
            NewTree = nit_tree:update(Tree, Id, Dragged),
            {noreply, render_diff(set_active_tree(Where, State, NewTree))};
        #text_view{} -> render_text_view(Where, Tree, Dragged, State)
    end.

render_text_view(Where, Tree, View, State) ->
    NewTree = nit_tree:update(Tree, View#text_view.id, View),
    NewState = set_active_tree(Where, State, NewTree),
    {_ActiveTree, FC, Ch, _Ids, _Where} = active_focus(NewState),
    Output = nit_render:render_text_view(NewTree, State#nit_state.bounds, FC, Ch, View#text_view.id),
    nit_tty:write(Output),
    %% The partial frame may contain wide graphemes. Invalidate the cell diff
    %% rather than round-tripping it; the next ordinary render is a full frame.
    {noreply, NewState#nit_state{prev_screen = undefined}}.

handle_input(escape, State = #nit_state{modal = Modal}) when Modal =/= undefined ->
    handle_close_modal(State);
handle_input(escape, State = #nit_state{fullscreen = #fullscreen{}, user_state = US}) ->
    exit_fullscreen(US, State, undefined);
handle_input({ctrl, $c}, State = #nit_state{callback = Cb, user_state = US}) ->
    case call_handler(Cb, quit, US) of
        {stop, _Reason, _NewUS} -> {stop, normal, State};
        _ -> {noreply, State}
    end;
handle_input({ctrl, $a}, State) ->
    case handle_input_select_all(State) of
        unhandled -> forward_event({ctrl, $a}, State);
        Result -> Result
    end;
handle_input(tab, State) ->
    handle_focus_next(State);
handle_input({key, btab}, State) ->
    handle_focus_prev(State);
handle_input(enter, State) ->
    handle_activate(State);
handle_input({key, page_up}, State = #nit_state{modal = Modal}) when Modal =/= undefined ->
    {noreply, State};
handle_input({key, page_down}, State = #nit_state{modal = Modal}) when Modal =/= undefined ->
    {noreply, State};
handle_input({key, page_up}, State) ->
    case handle_page(up, State) of
        unhandled -> forward_event({key, page_up}, State);
        Result -> Result
    end;
handle_input({key, page_down}, State) ->
    case handle_page(down, State) of
        unhandled -> forward_event({key, page_down}, State);
        Result -> Result
    end;
handle_input({key, {shift, Dir}}, State)
        when Dir =:= left; Dir =:= right; Dir =:= home; Dir =:= 'end' ->
    case handle_input_cursor(Dir, true, State) of
        unhandled -> forward_event({key, {shift, Dir}}, State);
        Result -> Result
    end;
handle_input({key, Dir}, State) when Dir =:= home; Dir =:= 'end' ->
    case handle_input_cursor(Dir, false, State) of
        unhandled -> forward_event({key, Dir}, State);
        Result -> Result
    end;
handle_input({key, Dir}, State) when Dir =:= up; Dir =:= down; Dir =:= left; Dir =:= right ->
    handle_arrow(Dir, State);
handle_input({char, Char}, State) when Char >= 32 ->
    handle_char_input(Char, State);
handle_input(backspace, State) ->
    handle_backspace(State);
handle_input(delete, State) ->
    handle_delete(State);
handle_input({mouse, click, left, Col, Row}, State = #nit_state{modal = Modal, bounds = Bounds}) when Modal =/= undefined ->
    handle_modal_click(Col, Row, Modal, Bounds, State);
handle_input({mouse, click, left, Col, Row}, State) ->
    handle_mouse_click(Col, Row, State);
handle_input({mouse, motion, left, Col, Row}, State) ->
    handle_input_drag(Col, Row, State);
handle_input({mouse, scroll, Dir, Col, Row}, State) when Dir =:= up; Dir =:= down ->
    handle_scroll(Dir, 1, Col, Row, State);
handle_input({mouse, scroll, _Dir, _Col, _Row}, State) ->
    {noreply, State};
handle_input({mouse, _, _, _, _}, State) ->
    {noreply, State};
handle_input(_Event, State = #nit_state{modal = Modal}) when Modal =/= undefined ->
    {noreply, State};
handle_input(Event, State) ->
    forward_event(Event, State).

%%====================================================================
%% Internal: Focus management (Tab = containers, Arrows = children)
%%====================================================================

handle_focus_next(State) ->
    {Tree, Current, _Ch, Ids, Where} = active_focus(State),
    {NewContainer, NewChild} = nit_engine:cycle_focus(next, Ids, Current, Tree),
    NewState0 = set_active(Where, State, Tree, NewContainer, NewChild, Ids),
    NewState = update_cursor_timer(NewState0),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

handle_focus_prev(State) ->
    {Tree, Current, _Ch, Ids, Where} = active_focus(State),
    {NewContainer, NewChild} = nit_engine:cycle_focus(prev, Ids, Current, Tree),
    NewState0 = set_active(Where, State, Tree, NewContainer, NewChild, Ids),
    NewState = update_cursor_timer(NewState0),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

handle_close_modal(State) ->
    NewState = deactivate_modal(State),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

%% Handle mouse clicks on modal elements
handle_modal_click(Col, Row, Modal, Bounds, State) ->
    case nit_hit:find_at(Modal, Col, Row, Bounds) of
        {button, ButtonId} ->
            handle_modal_button_click(ButtonId, Modal, State);
        _ ->
            {noreply, State}
    end.

handle_modal_button_click(ButtonId, Modal, State = #nit_state{callback = Cb, user_state = US}) ->
    %% Find the button in the modal and call user's handler
    case nit_focus:find_element(Modal, ButtonId) of
        #button{id = Id, on_click = Handler, enabled = true, visible = true} ->
            case call_handler(Cb, {click, Id, Handler}, US) of
                {noreply, NewUS} ->
                    do_update(fun(_) -> NewUS end, State);
                {modal, NewModal, NewUS} ->
                    NewState = activate_modal(State#nit_state{user_state = NewUS}, NewModal),
                    FinalState = render_diff(NewState),
                    {noreply, FinalState};
                Other ->
                    handle_special_result(Other, State, undefined)
            end;
        _ ->
            {noreply, State}
    end.

%%====================================================================
%% Internal: Element activation
%%====================================================================

handle_activate(State = #nit_state{bounds = _Bounds, callback = Cb, user_state = US}) ->
    {Tree, Container, FocusedChild, _Ids, _Where} = active_focus(State),
    case nit_engine:activation_target(Tree, Container, FocusedChild) of
        #button{} = Button ->
            handle_button_activate(Button, State);
        #input{id = Id, value = Value, on_submit = Handler} ->
            case call_handler(Cb, {submit, Id, Value, Handler}, US) of
                {noreply, NewUS} -> do_update(fun(_) -> NewUS end, State);
                {switch, NewModule, Args} -> do_switch(NewModule, Args, State);
                {push, NewModule, Args} -> do_push(NewModule, Args, State);
                {push, NewModule, Args, NewUS} -> do_push(NewModule, Args, State#nit_state{user_state = NewUS});
                {fullscreen, TargetId, NewUS} -> enter_fullscreen(TargetId, NewUS, State, undefined);
                {toggle_fullscreen, TargetId, NewUS} -> toggle_fullscreen(TargetId, NewUS, State, undefined);
                {exit_fullscreen, NewUS} -> exit_fullscreen(NewUS, State, undefined);
                pop -> do_pop(State);
                {stop, Reason, _NewUS} -> {stop, Reason, State}
            end;
        #list{id = Id, items = Items, selected = SelIdx} ->
            Event = {list_select, Id, SelIdx, nit_engine:list_selected_item(Items, SelIdx)},
            case call_handler_with_debug(Cb, Event, US, State) of
                {unhandled, NewUS, NewState} ->
                    apply_view_update(NewUS, NewState, Tree);
                {handled, {noreply, NewUS}, _} ->
                    apply_view_update(NewUS, State, Tree);
                {handled, {modal, Modal, NewUS}, _} ->
                    NewState = activate_modal(State#nit_state{user_state = NewUS}, Modal),
                    FinalState = render_diff(NewState),
                    {noreply, FinalState};
                {handled, {switch, NewModule, Args}, _} ->
                    do_switch(NewModule, Args, State);
                {handled, {push, NewModule, Args}, _} ->
                    do_push(NewModule, Args, State);
                {handled, {push, NewModule, Args, NewUS}, _} ->
                    do_push(NewModule, Args, State#nit_state{user_state = NewUS});
                {handled, pop, _} ->
                    do_pop(State);
                {handled, {stop, Reason, _NewUS}, _} ->
                    {stop, Reason, State};
                {handled, Other, _} ->
                    handle_special_result(Other, State, Tree)
            end;
        #table{id = Id, selected_row = SelRow} = Table ->
            %% Enter on a table - activate the selected row
            RowData = nit_engine:table_row_data(Table, SelRow),
            Event = {table_activate, Id, SelRow, RowData},
            handle_table_event(Event, Cb, US, State, Tree);
        #tree{id = Id, selected = SelId} when SelId =/= undefined ->
            handle_tree_activate(Id, SelId, Cb, US, State, Tree);
        #tree{} ->
            {noreply, State};
        _ ->
            case nit_focus:find_element(Tree, FocusedChild) of
                #button{} when FocusedChild =/= undefined ->
                    %% A rejected stale button focus must not activate a tab's table either.
                    {noreply, State};
                _ ->
                    %% Check for a tabs widget with a table (focused_child is tab id).
                    handle_activate_in_tabs(Container, Tree, Cb, US, State)
            end
    end.

%% Mouse activation is independent of focusability; keyboard callers first
%% resolve an eligible focus target. All paths still require an enabled button.
handle_button_activate(#button{id = Id, on_click = Handler, enabled = true, visible = true},
                       State = #nit_state{callback = Cb, user_state = US}) ->
    case call_handler(Cb, {click, Id, Handler}, US) of
        {noreply, NewUS} ->
            do_update(fun(_) -> NewUS end, State);
        {modal, Modal, NewUS} ->
            NewState = activate_modal(State#nit_state{user_state = NewUS}, Modal),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {switch, NewModule, Args} ->
            do_switch(NewModule, Args, State);
        {push, NewModule, Args} ->
            do_push(NewModule, Args, State);
        {push, NewModule, Args, NewUS} ->
            do_push(NewModule, Args, State#nit_state{user_state = NewUS});
        {fullscreen, TargetId, NewUS} ->
            enter_fullscreen(TargetId, NewUS, State, undefined);
        {toggle_fullscreen, TargetId, NewUS} ->
            toggle_fullscreen(TargetId, NewUS, State, undefined);
        {exit_fullscreen, NewUS} ->
            exit_fullscreen(NewUS, State, undefined);
        pop ->
            do_pop(State);
        {stop, Reason, _NewUS} ->
            {stop, Reason, State}
    end;
handle_button_activate(#button{}, State) ->
    {noreply, State}.

%% Handle Enter when focused on a tab that contains a table
handle_activate_in_tabs(Container, Tree, Cb, US, State) ->
    case nit_focus:find_element(Tree, Container) of
        #tabs{tabs = TabList, active_tab = ActiveTab0} ->
            ActiveTab = nit_engine:resolve_active_tab(ActiveTab0, [T#tab.id || T <- TabList]),
            case lists:keyfind(ActiveTab, #tab.id, TabList) of
                #tab{content = Content} ->
                    case nit_engine:find_table_in_content(Content) of
                        {ok, #table{id = Id, selected_row = SelRow} = Table} ->
                            RowData = nit_engine:table_row_data(Table, SelRow),
                            Event = {table_activate, Id, SelRow, RowData},
                            case call_handler_with_debug(Cb, Event, US, State) of
                                {unhandled, NewUS, NewState} ->
                                    apply_view_update(NewUS, NewState, Tree);
                                {handled, {noreply, NewUS}, _} ->
                                    apply_view_update(NewUS, State, Tree);
                                {handled, {modal, Modal, NewUS}, _} ->
                                    NewState = activate_modal(State#nit_state{user_state = NewUS}, Modal),
                                    FinalState = render_diff(NewState),
                                    {noreply, FinalState};
                                {handled, {switch, NewModule, Args}, _} ->
                                    do_switch(NewModule, Args, State);
                                {handled, {push, NewModule, Args}, _} ->
                                    do_push(NewModule, Args, State);
                                {handled, {push, NewModule, Args, NewUS}, _} ->
                                    do_push(NewModule, Args, State#nit_state{user_state = NewUS});
                                {handled, pop, _} ->
                                    do_pop(State);
                                {handled, {stop, Reason, _NewUS}, _} ->
                                    {stop, Reason, State};
                                {handled, Other, _} ->
                                    handle_special_result(Other, State, Tree)
                            end;
                        false ->
                            {noreply, State}
                    end;
                false ->
                    {noreply, State}
            end;
        _ ->
            {noreply, State}
    end.

%%====================================================================
%% Internal: Arrow key navigation within container
%%====================================================================

handle_arrow(Dir, State = #nit_state{bounds = Bounds, callback = Cb, user_state = US}) ->
    case handle_input_cursor(Dir, false, State) of
        unhandled ->
            {Tree, Container, Child, _Ids, Where} = active_focus(State),
            handle_arrow_non_input(Dir, State, Container, Child, Tree, Bounds, Cb, US, Where);
        Result ->
            Result
    end.

handle_arrow_non_input(Dir, State, undefined, Child, Tree, _Bounds, _Cb, _US, modal) ->
    %% Modal subtree without a #box{focusable=true} container: navigate
    %% across the modal's flat list of focusable buttons/inputs.
    FlatIds = nit_focus:collect_children(#box{children = modal_children(Tree)}, undefined),
    case {Dir, FlatIds} of
        {_, []} -> {noreply, State};
        {up, _} ->
            NewChild = nit_focus:prev_focus(FlatIds, Child),
            navigate_modal_to_child(State, NewChild);
        {down, _} ->
            NewChild = nit_focus:next_focus(FlatIds, Child),
            navigate_modal_to_child(State, NewChild);
        {left, _} ->
            NewChild = nit_focus:prev_focus(FlatIds, Child),
            navigate_modal_to_child(State, NewChild);
        {right, _} ->
            NewChild = nit_focus:next_focus(FlatIds, Child),
            navigate_modal_to_child(State, NewChild)
    end;
handle_arrow_non_input(Dir, State, Container, Child, Tree, Bounds, Cb, US, _Where) ->
    %% Get children of current container
    ChildIds = nit_focus:collect_children(Tree, Container),
    case nit_focus:find_element(Tree, Container) of
        #tabs{id = Id, tabs = TabList, active_tab = ActiveTab} = Tabs ->
            %% For tabs: left/right navigates tabs, up/down navigates within active tab content
            case Dir of
                left ->
                    NewTabs = nit_engine:navigate_tabs(left, Tabs),
                    NewActiveTab = NewTabs#tabs.active_tab,
                    NewTree = nit_tree:update(Tree, Container, NewTabs),
                    NewUS = case call_handler(Cb, {tab_change, Id, NewActiveTab}, US) of
                        {noreply, S} -> S;
                        _ -> US
                    end,
                    NewState = State#nit_state{tree = NewTree, user_state = NewUS, focused_child = NewActiveTab},
                    FinalState = render_diff(NewState),
                    {noreply, FinalState};
                right ->
                    NewTabs = nit_engine:navigate_tabs(right, Tabs),
                    NewActiveTab = NewTabs#tabs.active_tab,
                    NewTree = nit_tree:update(Tree, Container, NewTabs),
                    NewUS = case call_handler(Cb, {tab_change, Id, NewActiveTab}, US) of
                        {noreply, S} -> S;
                        _ -> US
                    end,
                    NewState = State#nit_state{tree = NewTree, user_state = NewUS, focused_child = NewActiveTab},
                    FinalState = render_diff(NewState),
                    {noreply, FinalState};
                UpOrDown when UpOrDown =:= up; UpOrDown =:= down ->
                    %% Navigate within active tab content (e.g., table rows)
                    %% Default to first tab if active_tab is undefined
                    EffectiveTab = case ActiveTab of
                        undefined -> case TabList of [#tab{id = First}|_] -> First; [] -> undefined end;
                        _ -> ActiveTab
                    end,
                    case lists:keyfind(EffectiveTab, #tab.id, TabList) of
                        #tab{content = Content} ->
                            case nit_engine:find_table_in_content(Content) of
                                {ok, Table} ->
                                    NewTable = nit_engine:navigate_table(UpOrDown, Table, Tree, Bounds),
                                    NewTabs = nit_engine:update_tab_content(Tabs, EffectiveTab, Table, NewTable),
                                    NewTree = nit_tree:update(Tree, Container, NewTabs),
                                    Event = {table_select, NewTable#table.id, NewTable#table.selected_row,
                                             nit_engine:table_row_data(NewTable, NewTable#table.selected_row)},
                                    NewUS = nit_engine:selection_user_state(Cb, Event, US),
                                    case _Where of
                                        main ->
                                            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                                        modal ->
                                            NewState = set_active_tree(modal,
                                                State#nit_state{user_state = NewUS}, NewTree),
                                            {noreply, render_diff(NewState)}
                                    end;
                                false ->
                                    {noreply, State}
                            end;
                        false ->
                            {noreply, State}
                    end
            end;
        #box{} ->
            %% For box, navigate focused child widgets before switching child focus.
            case nit_engine:navigate_element(Dir, Child, Tree, Bounds, Cb, US) of
                {ok, NewTree, NewUS} ->
                    case _Where of
                        main ->
                            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                        modal ->
                            NewState = set_active_tree(modal,
                                                       State#nit_state{user_state = NewUS},
                                                       NewTree),
                            {noreply, render_diff(NewState)}
                    end;
                unhandled ->
                    case Dir of
                        up ->
                            NewChild = nit_focus:prev_focus(ChildIds, Child),
                            NewState0 = set_active_child(_Where, State, NewChild),
                            NewState = update_cursor_timer(NewState0),
                            FinalState = render_diff(NewState),
                            {noreply, FinalState};
                        down ->
                            NewChild = nit_focus:next_focus(ChildIds, Child),
                            NewState0 = set_active_child(_Where, State, NewChild),
                            NewState = update_cursor_timer(NewState0),
                            FinalState = render_diff(NewState),
                            {noreply, FinalState};
                        _ ->
                            {noreply, State}
                    end
            end;
        _ ->
            %% Container is a navigable element (table, list, tree, scroll)
            case nit_engine:navigate_element(Dir, Container, Tree, Bounds, Cb, US) of
                {ok, NewTree, NewUS} ->
                    case _Where of
                        main ->
                            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                        modal ->
                            NewState = set_active_tree(modal,
                                                       State#nit_state{user_state = NewUS},
                                                       NewTree),
                            {noreply, render_diff(NewState)}
                    end;
                unhandled ->
                    {noreply, State}
            end
    end.

navigate_modal_to_child(State, NewChild) ->
    NewState0 = set_active_child(modal, State, NewChild),
    NewState = update_cursor_timer(NewState0),
    {noreply, render_diff(NewState)}.

handle_page(Dir, State = #nit_state{focused_container = Container, focused_child = Child,
                                    tree = Tree, bounds = Bounds,
                                    callback = Cb, user_state = US}) ->
    case nit_focus:find_element(Tree, Container) of
        #tabs{tabs = TabList, active_tab = ActiveTab0} = Tabs ->
            ActiveTab = nit_engine:resolve_active_tab(ActiveTab0, [T#tab.id || T <- TabList]),
            case lists:keyfind(ActiveTab, #tab.id, TabList) of
                #tab{content = Content} ->
                    case nit_engine:page_navigate_tab_content(Dir, Container, Tabs, Content, Tree, Bounds, Cb, US) of
                        {ok, NewTree, NewUS} ->
                            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                        unhandled ->
                            unhandled
                    end;
                false ->
                    unhandled
            end;
        #box{} ->
            case nit_engine:page_navigate_element(Dir, Child, Tree, Bounds, Cb, US) of
                {ok, NewTree, NewUS} ->
                    apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                unhandled ->
                    unhandled
            end;
        _ ->
            case nit_engine:page_navigate_element(Dir, Container, Tree, Bounds, Cb, US) of
                {ok, NewTree, NewUS} ->
                    apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
                unhandled ->
                    unhandled
            end
    end.

%%====================================================================
%% Internal: Text input handling
%%====================================================================

handle_char_input(Char, State = #nit_state{callback = Cb, user_state = US}) ->
    {Tree, _FC, Child, _Ids, Where} = active_focus(State),
    InputId = focused_input_id(State),
    case nit_engine:apply_char_input(Tree, InputId, Char) of
        {ok, NewTree, Id, NewValue} ->
            NewUS = case call_handler(Cb, {input, Id, NewValue}, US) of
                {noreply, S} -> S;
                _ -> US
            end,
            NewState = set_active_tree(Where, State#nit_state{user_state = NewUS}, NewTree),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        false ->
            case {Char, nit_focus:find_element(Tree, Child)} of
                {32, #button{enabled = true, visible = true, focusable = true} = Button}
                        when Child =/= undefined ->
                    handle_button_activate(Button, State);
                {32, #button{}} when Child =/= undefined ->
                    {noreply, State};
                _ when Where =:= modal ->
                    %% Modal buttons must not leak character shortcuts to the main view.
                    {noreply, State};
                _ ->
                    forward_event({char, Char}, State)
            end
    end.

handle_backspace(State = #nit_state{callback = Cb, user_state = US}) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    InputId = focused_input_id(State),
    case nit_engine:apply_backspace(Tree, InputId) of
        {ok, NewTree, Id, NewValue} ->
            NewUS = case call_handler(Cb, {input, Id, NewValue}, US) of
                {noreply, S} -> S;
                _ -> US
            end,
            NewState = set_active_tree(Where, State#nit_state{user_state = NewUS}, NewTree),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        false when InputId =/= undefined; State#nit_state.modal =/= undefined ->
            %% A focused input consumes boundary edits; modals isolate input.
            {noreply, State};
        false ->
            forward_event(backspace, State)
    end.

handle_delete(State = #nit_state{callback = Cb, user_state = US}) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    InputId = focused_input_id(State),
    case nit_engine:apply_delete_input(Tree, InputId) of
        {ok, NewTree, Id, NewValue} ->
            NewUS = case call_handler(Cb, {input, Id, NewValue}, US) of
                {noreply, S} -> S;
                _ -> US
            end,
            NewState = set_active_tree(Where, State#nit_state{user_state = NewUS}, NewTree),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        false when InputId =/= undefined; State#nit_state.modal =/= undefined ->
            %% A focused input consumes boundary edits; modals isolate input.
            {noreply, State};
        false ->
            forward_event(delete, State)
    end.

handle_input_cursor(Dir, _Select, _State)
        when Dir =/= left, Dir =/= right, Dir =/= home, Dir =/= 'end' ->
    unhandled;
handle_input_cursor(Dir, Select, State) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    case focused_input_id(State) of
        undefined ->
            unhandled;
        InputId ->
            case nit_engine:move_input_cursor(Tree, InputId, Dir, Select) of
                {ok, NewTree} ->
                    render_input_state(Where, NewTree, State);
                false ->
                    unhandled
            end
    end.

handle_input_select_all(State) ->
    {Tree, _FC, _Ch, _Ids, Where} = active_focus(State),
    case focused_input_id(State) of
        undefined ->
            unhandled;
        InputId ->
            case nit_engine:select_all_input(Tree, InputId) of
                {ok, NewTree} ->
                    render_input_state(Where, NewTree, State);
                false ->
                    unhandled
            end
    end.

handle_input_drag(_Col, _Row, State = #nit_state{modal = Modal}) when Modal =/= undefined ->
    {noreply, State};
handle_input_drag(Col, _Row, State = #nit_state{tree = Tree, bounds = Bounds}) ->
    case focused_input_id(State) of
        undefined ->
            {noreply, State};
        InputId ->
            case nit_focus:find_element(Tree, InputId) of
                #input{} = Input ->
                    case nit_bounds:find_element_bounds(Tree, InputId, Bounds) of
                        {ok, InputBounds} ->
                            Pos = input_position_from_col(Input, InputBounds, Col),
                            case nit_engine:position_input_cursor(Tree, InputId, Pos, true) of
                                {ok, NewTree} -> render_input_state(main, NewTree, State);
                                false -> {noreply, State}
                            end;
                        not_found ->
                            {noreply, State}
                    end;
                _ ->
                    {noreply, State}
            end
    end.

render_input_state(Where, NewTree, State) ->
    NewState0 = set_active_tree(Where, State, NewTree),
    NewState = update_cursor_timer(NewState0),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

focused_input_id(State) ->
    {Tree, FocusedContainer, FocusedChild, _Ids, _Where} = active_focus(State),
    case nit_focus:find_element(Tree, FocusedChild) of
        #input{} ->
            FocusedChild;
        _ ->
            case nit_focus:find_element(Tree, FocusedContainer) of
                #input{} -> FocusedContainer;
                _ -> undefined
            end
    end.

input_position_from_col(#input{value = Value}, #bounds{x = X}, Col) ->
    Len = length(input_chars(Value)),
    min(max(0, Col - X - 2), Len).

input_chars(Value) when is_binary(Value) ->
    unicode:characters_to_list(Value);
input_chars(Value) when is_list(Value) ->
    unicode:characters_to_list(unicode:characters_to_binary(Value)).


%%====================================================================
%% Internal: Mouse handling
%%====================================================================

handle_scroll(Dir, Lines, Col, Row, State = #nit_state{tree = Tree, bounds = Bounds}) ->
    case nit_hit:find_at(Tree, Col, Row, Bounds) of
        {list_item, ListId, _ItemIdx} ->
            scroll_list(Dir, Lines, ListId, State);
        {list, ListId} ->
            scroll_list(Dir, Lines, ListId, State);
        {table_row, TableId, _RowIdx} ->
            scroll_table(Dir, Lines, TableId, State);
        {table_cell, TableId, _RowIdx, _ColumnId} ->
            scroll_table(Dir, Lines, TableId, State);
        {table, TableId} ->
            scroll_table(Dir, Lines, TableId, State);
        {tree_toggle, TreeId, _NodeId} ->
            scroll_tree(Dir, Lines, TreeId, State);
        {tree_node, TreeId, _NodeId} ->
            scroll_tree(Dir, Lines, TreeId, State);
        {tree, TreeId} ->
            scroll_tree(Dir, Lines, TreeId, State);
        _ ->
            case nit_engine:find_scroll_at(Tree, Col, Row, Bounds) of
                {ok, ScrollId} ->
                    scroll_container(Dir, Lines, ScrollId, State);
                not_found ->
                    scroll_focused(Dir, Lines, State)
            end
    end.

scroll_list(Dir, Lines, ListId, State = #nit_state{tree = Tree, bounds = Bounds,
                                                   callback = Cb, user_state = US}) ->
    case nit_focus:find_element(Tree, ListId) of
        #list{} = List ->
            NewList = nit_engine:navigate_list(Dir, Lines, List, Tree, Bounds),
            NewTree = nit_tree:update(Tree, ListId, NewList),
            Event = {list_select, ListId, NewList#list.selected,
                     nit_engine:list_selected_item(NewList#list.items, NewList#list.selected)},
            NewUS = nit_engine:selection_user_state(Cb, Event, US),
            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
        _ ->
            {noreply, State}
    end.

scroll_table(Dir, Lines, TableId, State = #nit_state{tree = Tree, bounds = Bounds,
                                                     callback = Cb, user_state = US}) ->
    case nit_focus:find_element(Tree, TableId) of
        #table{} = Table ->
            NewTable = nit_engine:navigate_table(Dir, Lines, Table, Tree, Bounds),
            NewTree = nit_tree:update(Tree, TableId, NewTable),
            Event = {table_select, TableId, NewTable#table.selected_row,
                     nit_engine:table_row_data(NewTable, NewTable#table.selected_row)},
            NewUS = nit_engine:selection_user_state(Cb, Event, US),
            apply_view_update(NewUS, State#nit_state{tree = NewTree}, NewTree);
        _ ->
            {noreply, State}
    end.

scroll_tree(Dir, Lines, TreeId, State = #nit_state{tree = Tree, bounds = Bounds,
                                                   user_state = US}) ->
    case nit_focus:find_element(Tree, TreeId) of
        #tree{} = TreeEl ->
            NewTreeEl = nit_engine:scroll_tree(Dir, Lines, TreeEl, Tree, Bounds),
            NewTree = nit_tree:update(Tree, TreeId, NewTreeEl),
            apply_view_update(US, State#nit_state{tree = NewTree}, NewTree);
        _ ->
            {noreply, State}
    end.

scroll_container(Dir, Lines, ScrollId, State = #nit_state{tree = Tree, bounds = Bounds}) ->
    case nit_focus:find_element(Tree, ScrollId) of
        #scroll{} = Scroll ->
            NewScroll = nit_engine:navigate_scroll(Dir, Lines, Scroll, Tree, Bounds),
            NewTree = nit_tree:update(Tree, ScrollId, NewScroll),
            NewState = State#nit_state{tree = NewTree},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        _ ->
            {noreply, State}
    end.

scroll_focused(Dir, Lines, State = #nit_state{tree = Tree,
                                              focused_child = FocusedChild,
                                              focused_container = FocusedContainer}) ->
    case nit_engine:scroll_target(Tree, FocusedChild, FocusedContainer) of
        {list, Id} ->
            scroll_list(Dir, Lines, Id, State);
        {table, Id} ->
            scroll_table(Dir, Lines, Id, State);
        {tree, Id} ->
            scroll_tree(Dir, Lines, Id, State);
        {scroll, Id} ->
            scroll_container(Dir, Lines, Id, State);
        {text_view, _Id} when State#nit_state.modal =/= undefined ->
            {noreply, State};
        {text_view, Id} ->
            case nit_bounds:find_element_bounds(Tree, Id, State#nit_state.bounds) of
                {ok, Resolved} ->
                    View = nit_focus:find_element(Tree, Id),
                    NewView = nit_el_text_view:scroll(View, Dir, Lines, Resolved),
                    render_text_view(main, Tree, NewView, State);
                not_found -> {noreply, State}
            end;
        undefined ->
            {noreply, State}
    end.


handle_mouse_click(Col, Row, State = #nit_state{tree = Tree, bounds = Bounds,
                                                callback = Cb, user_state = US}) ->
    case nit_hit:find_at(Tree, Col, Row, Bounds) of
        {tab, TabsId, TabId} ->
            case nit_focus:find_element(Tree, TabsId) of
                #tabs{} = Tabs ->
                    NewTabs = Tabs#tabs{active_tab = TabId},
                    NewTree = nit_tree:update(Tree, TabsId, NewTabs),
                    NewUS = case call_handler(Cb, {tab_change, TabsId, TabId}, US) of
                        {noreply, S} -> S;
                        _ -> US
                    end,
                    NewState = State#nit_state{tree = NewTree,
                                               user_state = NewUS,
                                               focused_container = TabsId,
                                               focused_child = TabId},
                    FinalState = render_diff(NewState),
                    {noreply, FinalState};
                _ -> {noreply, State}
            end;
        {tabs_container, TabsId} ->
            %% Clicked on tabs widget but not on a specific tab
            ChildIds = nit_focus:collect_children(Tree, TabsId),
            FirstChild = case ChildIds of [C|_] -> C; [] -> undefined end,
            NewState = State#nit_state{focused_container = TabsId, focused_child = FirstChild},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {box, BoxId} ->
            %% Clicked on box container (border or empty space)
            ChildIds = nit_focus:collect_children(Tree, BoxId),
            FirstChild = case ChildIds of [C|_] -> C; [] -> undefined end,
            NewState = State#nit_state{focused_container = BoxId, focused_child = FirstChild},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {scroll, ScrollId} ->
            %% Focus the viewport, not an arbitrary interactive child within it.
            Container = nit_engine:focus_container_for(Tree, ScrollId),
            NewState0 = State#nit_state{focused_container = Container, focused_child = ScrollId},
            NewState = update_cursor_timer(NewState0),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {button, ButtonId} ->
            case nit_focus:find_element(Tree, ButtonId) of
                #button{enabled = true, visible = true, focusable = Focusable} = Button ->
                    %% Mouse-only buttons activate without stealing keyboard focus.
                    NewState = case Focusable of
                        true ->
                            Container = nit_engine:focus_container_for(Tree, ButtonId),
                            State#nit_state{focused_container = Container, focused_child = ButtonId};
                        false -> State
                    end,
                    handle_button_activate(Button, NewState);
                _ ->
                    {noreply, State}
            end;
        {input, InputId} ->
            %% Find which container owns this input
            Container = nit_engine:focus_container_for(Tree, InputId),
            case nit_focus:find_element(Tree, InputId) of
                #input{} = Input ->
                    case nit_bounds:find_element_bounds(Tree, InputId, Bounds) of
                        {ok, InputBounds} ->
                            Pos = input_position_from_col(Input, InputBounds, Col),
                            case nit_engine:start_input_selection(Tree, InputId, Pos) of
                                {ok, NewTree} ->
                                    NewState0 = State#nit_state{
                                        tree = NewTree,
                                        focused_container = Container,
                                        focused_child = InputId
                                    },
                                    NewState = update_cursor_timer(NewState0),
                                    FinalState = render_diff(NewState),
                                    {noreply, FinalState};
                                false ->
                                    {noreply, State}
                            end;
                        not_found ->
                            {noreply, State}
                    end;
                _ ->
                    {noreply, State}
            end;
        {table_header, TableId, ColumnId} ->
            case nit_focus:find_element(Tree, TableId) of
                #table{} = Table ->
                    Container = nit_engine:focus_container_for(Tree, TableId),
                    FocusedState = State#nit_state{focused_container = Container,
                                                  focused_child = TableId},
                    SortedTable = nit_el_table:toggle_sort(Table, ColumnId),
                    case SortedTable =:= Table of
                        false ->
                            NewTree = nit_tree:update(Tree, TableId, SortedTable),
                            Event = {table_header_click, TableId, ColumnId},
                            NewUS = nit_engine:selection_user_state(Cb, Event, US),
                            apply_view_update(NewUS, FocusedState#nit_state{tree = NewTree}, NewTree);
                        true ->
                            Event = {table_header_click, TableId, ColumnId},
                            case call_handler_with_debug(Cb, Event, US, FocusedState) of
                                {unhandled, NewUS, NewState} ->
                                    do_update(fun(_) -> NewUS end, NewState);
                                {handled, {noreply, NewUS}, _} ->
                                    do_update(fun(_) -> NewUS end, FocusedState);
                                {handled, {modal, Modal, NewUS}, _} ->
                                    NewState = activate_modal(FocusedState#nit_state{user_state = NewUS}, Modal),
                                    FinalState = render_diff(NewState),
                                    {noreply, FinalState};
                                {handled, {switch, NewModule, Args}, _} ->
                                    do_switch(NewModule, Args, FocusedState);
                                {handled, {push, NewModule, Args}, _} ->
                                    do_push(NewModule, Args, FocusedState);
                                {handled, {push, NewModule, Args, NewUS}, _} ->
                                    do_push(NewModule, Args, FocusedState#nit_state{user_state = NewUS});
                                {handled, pop, _} ->
                                    do_pop(FocusedState);
                                {handled, {stop, Reason, _NewUS}, _} ->
                                    {stop, Reason, FocusedState};
                                {handled, Other, _} ->
                                    handle_special_result(Other, FocusedState, undefined)
                            end
                    end;
                _ -> {noreply, State}
            end;
        {table_cell, TableId, RowIdx, ColumnId} ->
            handle_table_click(TableId, RowIdx, {cell, ColumnId}, State);
        {table_row, TableId, RowIdx} ->
            handle_table_click(TableId, RowIdx, row, State);
        {table, TableId} ->
            %% Clicked on table but not on a specific row
            Container = nit_engine:focus_container_for(Tree, TableId),
            NewState = State#nit_state{focused_container = Container, focused_child = TableId},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {list_item, ListId, ItemIdx} ->
            %% Click on a specific list item - select it and notify callback
            case nit_focus:find_element(Tree, ListId) of
                #list{} = List ->
                    NewList = List#list{selected = ItemIdx},
                    NewTree = nit_tree:update(Tree, ListId, NewList),
                    Container = nit_engine:focus_container_for(Tree, ListId),
                    Event = {list_select, ListId, ItemIdx,
                             nit_engine:list_selected_item(NewList#list.items, ItemIdx)},
                    NewUS = nit_engine:selection_user_state(Cb, Event, US),
                    apply_view_update(NewUS, State#nit_state{tree = NewTree,
                                               focused_container = Container,
                                               focused_child = ListId}, NewTree);
                _ -> {noreply, State}
            end;
        {list, ListId} ->
            %% Clicked on list but not on a specific item
            Container = nit_engine:focus_container_for(Tree, ListId),
            NewState = State#nit_state{focused_container = Container, focused_child = ListId},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {tree_toggle, TreeId, NodeId} ->
            case nit_focus:find_element(Tree, TreeId) of
                #tree{} = TreeEl ->
                    Container = nit_engine:focus_container_for(Tree, TreeId),
                    FocusedState = State#nit_state{focused_container = Container,
                                                  focused_child = TreeId},
                    SelectedTreeEl = nit_tree_nav:select(NodeId, TreeEl, Bounds),
                    NewTreeEl = nit_tree_nav:toggle_selected(SelectedTreeEl, Bounds),
                    NewTree = nit_tree:update(Tree, TreeId, NewTreeEl),
                    NewUS = nit_engine:maybe_tree_selection_user_state(Cb, TreeEl, NewTreeEl, US),
                    apply_view_update(NewUS, FocusedState#nit_state{tree = NewTree,
                                                                    user_state = NewUS}, NewTree);
                _ ->
                    {noreply, State}
            end;
        {tree_node, TreeId, NodeId} ->
            case nit_focus:find_element(Tree, TreeId) of
                #tree{} = TreeEl ->
                    Container = nit_engine:focus_container_for(Tree, TreeId),
                    FocusedState = State#nit_state{focused_container = Container,
                                                  focused_child = TreeId},
                    WasSelected = TreeEl#tree.selected =:= NodeId,
                    NewTreeEl = nit_tree_nav:select(NodeId, TreeEl, Bounds),
                    NewTree = nit_tree:update(Tree, TreeId, NewTreeEl),
                    NewUS = nit_engine:maybe_tree_selection_user_state(Cb, TreeEl, NewTreeEl, US),
                    NewState = FocusedState#nit_state{tree = NewTree, user_state = NewUS},
                    case WasSelected of
                        true ->
                            handle_tree_activate(TreeId, NodeId, Cb, NewUS, NewState, NewTree);
                        false ->
                            apply_view_update(NewUS, NewState, NewTree)
                    end;
                _ ->
                    {noreply, State}
            end;
        {tree, TreeId} ->
            Container = nit_engine:focus_container_for(Tree, TreeId),
            NewState = State#nit_state{focused_container = Container, focused_child = TreeId},
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {status_bar_item, Key} ->
            handle_shortcut_click(Key, State);
        not_found ->
            forward_event({mouse, click, left, Col, Row}, State, Tree)
    end.

%% Row and cell clicks share native selection/focus before notifying the app.
handle_table_click(TableId, RowIdx, Target,
                    State = #nit_state{tree = Tree, callback = Cb, user_state = US}) ->
    case nit_focus:find_element(Tree, TableId) of
        #table{} = Table ->
            Container = nit_engine:focus_container_for(Tree, TableId),
            NewTable = Table#table{selected_row = RowIdx},
            NewTree = nit_tree:update(Tree, TableId, NewTable),
            FocusedState = State#nit_state{tree = NewTree, focused_container = Container,
                                          focused_child = TableId},
            case Target of
                {cell, ColumnId} ->
                    Event = {table_cell_click, TableId, RowIdx, ColumnId,
                             nit_engine:table_row_data(NewTable, RowIdx)},
                    handle_table_event(Event, Cb, US, FocusedState, NewTree);
                row ->
                    case Table#table.activate_on_click orelse
                         (Table#table.activate_on_reclick andalso
                          Table#table.selected_row =:= RowIdx) of
                        true ->
                            %% No intervening table_select callback or view rebuild.
                            handle_activate(FocusedState);
                        false ->
                            Event = {table_select, TableId, RowIdx,
                                     nit_engine:table_row_data(NewTable, RowIdx)},
                            NewUS = nit_engine:selection_user_state(Cb, Event, US),
                            apply_view_update(NewUS, FocusedState, NewTree)
                    end
            end;
        _ -> {noreply, State}
    end.

handle_table_event(Event, Cb, US, State, Tree) ->
    case call_handler_with_debug(Cb, Event, US, State) of
        {unhandled, NewUS, NewState} ->
            apply_view_update(NewUS, NewState, Tree);
        {handled, {noreply, NewUS}, _} ->
            apply_view_update(NewUS, State, Tree);
        {handled, {modal, Modal, NewUS}, _} ->
            NewState = activate_modal(State#nit_state{user_state = NewUS}, Modal),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {handled, {switch, NewModule, Args}, _} ->
            do_switch(NewModule, Args, State);
        {handled, {push, NewModule, Args}, _} ->
            do_push(NewModule, Args, State);
        {handled, {push, NewModule, Args, NewUS}, _} ->
            do_push(NewModule, Args, State#nit_state{user_state = NewUS});
        {handled, pop, _} ->
            do_pop(State);
        {handled, {stop, Reason, _NewUS}, _} ->
            {stop, Reason, State};
        {handled, Other, _} ->
            handle_special_result(Other, State, Tree)
    end.

handle_tree_activate(TreeId, NodeId, Cb, US, State, MergeFromTree) ->
    Event = {tree_activate, TreeId, NodeId},
    case call_handler_with_debug(Cb, Event, US, State) of
        {unhandled, NewUS, NewState} ->
            apply_view_update(NewUS, NewState, MergeFromTree);
        {handled, {noreply, NewUS}, _} ->
            apply_view_update(NewUS, State, MergeFromTree);
        {handled, {modal, Modal, NewUS}, _} ->
            NewState = activate_modal(State#nit_state{user_state = NewUS}, Modal),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {handled, {switch, NewModule, Args}, _} ->
            do_switch(NewModule, Args, State);
        {handled, {push, NewModule, Args}, _} ->
            do_push(NewModule, Args, State);
        {handled, {push, NewModule, Args, NewUS}, _} ->
            do_push(NewModule, Args, State#nit_state{user_state = NewUS});
        {handled, pop, _} ->
            do_pop(State);
        {handled, {stop, Reason, _NewUS}, _} ->
            {stop, Reason, State};
        {handled, Other, _} ->
            handle_special_result(Other, State, MergeFromTree)
    end.

%%====================================================================
%% Internal: State update and rendering
%%====================================================================

do_update(UpdateFun, State = #nit_state{user_state = US}) ->
    NewUS = UpdateFun(US),
    NewState = rebuild_view_state(NewUS, State, undefined),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

apply_view_update(NewUS, State, MergeFromTree) ->
    NewState = rebuild_view_state(NewUS, State, MergeFromTree),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

rebuild_view_state(NewUS, State = #nit_state{fullscreen = undefined}, MergeFromTree) ->
    BaseTree = rebuild_base_tree(NewUS, State, MergeFromTree),
    {Container, Child, ContainerIds} =
        resolve_focus(BaseTree, State#nit_state.focused_container,
                      State#nit_state.focused_child),
    State#nit_state{
        user_state = NewUS,
        tree = BaseTree,
        text_view_drag = undefined,
        focused_container = Container,
        focused_child = Child,
        container_ids = ContainerIds
    };
rebuild_view_state(NewUS, State = #nit_state{fullscreen = FS0}, MergeFromTree) ->
    BaseTree = rebuild_base_tree(NewUS, State, MergeFromTree),
    case fullscreen_tree(BaseTree, FS0#fullscreen.id) of
        {ok, FullTree} ->
            {Container, Child, ContainerIds} =
                resolve_focus(FullTree, State#nit_state.focused_container,
                              State#nit_state.focused_child),
            State#nit_state{
                user_state = NewUS,
                tree = FullTree,
                text_view_drag = undefined,
                fullscreen = FS0#fullscreen{tree = BaseTree},
                focused_container = Container,
                focused_child = Child,
                container_ids = ContainerIds
            };
        not_found ->
            {Container, Child, ContainerIds} =
                resolve_focus(BaseTree, FS0#fullscreen.focused_container,
                              FS0#fullscreen.focused_child),
            State#nit_state{
                user_state = NewUS,
                tree = BaseTree,
                text_view_drag = undefined,
                fullscreen = undefined,
                focused_container = Container,
                focused_child = Child,
                container_ids = ContainerIds
            }
    end.

rebuild_base_tree(NewUS, State = #nit_state{callback = Cb}, MergeFromTree) ->
    SourceTree = merge_source_tree(State, MergeFromTree),
    RawTree = nit_engine:call_view(Cb, NewUS, SourceTree),
    nit_tree:merge_state(SourceTree, RawTree, input_merge_mode(MergeFromTree)).

%% Before native-state preservation was extended to async/event rebuilds, these
%% paths could replace inputs (e.g. clear on submit). Keep that behavior without
%% resetting table/tree/list selections or scrolling. Explicit native updates
%% and ticks still preserve the user's unfinished input and cursor selection.
input_merge_mode(undefined) -> replace_inputs;
input_merge_mode(_NativeTree) -> preserve_inputs.

%% Async updates/events use the active tree just like ticks. Widgets that
%% explicitly own their state (e.g. controlled tables) opt out in merge_state.
merge_source_tree(#nit_state{fullscreen = undefined, tree = Tree}, undefined) ->
    Tree;
merge_source_tree(#nit_state{fullscreen = undefined}, MergeFromTree) ->
    MergeFromTree;
merge_source_tree(#nit_state{fullscreen = #fullscreen{id = Id, tree = BaseTree},
                             tree = FullTree}, undefined) ->
    nit_tree:update(BaseTree, Id, FullTree);
merge_source_tree(#nit_state{fullscreen = #fullscreen{id = Id, tree = BaseTree}}, MergeFromTree) ->
    nit_tree:update(BaseTree, Id, MergeFromTree).

resolve_focus(Tree, CurrentContainer, CurrentChild) ->
    ContainerIds = nit_focus:collect_containers(Tree),
    Container = case lists:member(CurrentContainer, ContainerIds) of
        true -> CurrentContainer;
        false -> case ContainerIds of [C | _] -> C; [] -> undefined end
    end,
    ChildIds = nit_focus:collect_children(Tree, Container),
    Child = case lists:member(CurrentChild, ChildIds) of
        true -> CurrentChild;
        false -> case ChildIds of [Ch | _] -> Ch; [] -> undefined end
    end,
    {Container, Child, ContainerIds}.

fullscreen_focus(Tree, Id) ->
    ContainerIds = nit_focus:collect_containers(Tree),
    Container = case lists:member(Id, ContainerIds) of
        true -> Id;
        false -> case ContainerIds of [C | _] -> C; [] -> undefined end
    end,
    ChildIds = nit_focus:collect_children(Tree, Container),
    Child = case ChildIds of [Ch | _] -> Ch; [] -> undefined end,
    {Container, Child, ContainerIds}.

enter_fullscreen(Id, NewUS, State, MergeFromTree) ->
    BaseTree = rebuild_base_tree(NewUS, State, MergeFromTree),
    case fullscreen_tree(BaseTree, Id) of
        {ok, FullTree} ->
            {Container, Child, ContainerIds} = fullscreen_focus(FullTree, Id),
            Saved = fullscreen_saved_state(Id, BaseTree, State),
            NewState = State#nit_state{
                user_state = NewUS,
                tree = FullTree,
                text_view_drag = undefined,
                scrollbar_drag = undefined,
                fullscreen = Saved,
                focused_container = Container,
                focused_child = Child,
                container_ids = ContainerIds,
                prev_screen = undefined
            },
            nit_tty:clear(),
            {noreply, render_diff(NewState)};
        not_found ->
            apply_view_update(NewUS, State, MergeFromTree)
    end.

fullscreen_saved_state(Id, BaseTree, #nit_state{fullscreen = undefined} = State) ->
    #fullscreen{
        id = Id,
        tree = BaseTree,
        focused_container = State#nit_state.focused_container,
        focused_child = State#nit_state.focused_child,
        container_ids = State#nit_state.container_ids
    };
fullscreen_saved_state(Id, BaseTree, #nit_state{fullscreen = FS}) ->
    FS#fullscreen{id = Id, tree = BaseTree}.

toggle_fullscreen(Id, NewUS, State = #nit_state{fullscreen = #fullscreen{id = Id}},
                  MergeFromTree) ->
    exit_fullscreen(NewUS, State, MergeFromTree);
toggle_fullscreen(Id, NewUS, State, MergeFromTree) ->
    enter_fullscreen(Id, NewUS, State, MergeFromTree).

exit_fullscreen(NewUS, State = #nit_state{fullscreen = undefined}, MergeFromTree) ->
    apply_view_update(NewUS, State, MergeFromTree);
exit_fullscreen(NewUS, State = #nit_state{fullscreen = FS, callback = Cb,
                                          tree = FullTree}, MergeFromTree) ->
    BaseWithActive = nit_tree:update(FS#fullscreen.tree, FS#fullscreen.id, FullTree),
    BaseTree = nit_tree:merge_state(BaseWithActive, nit_engine:call_view(Cb, NewUS, BaseWithActive),
                                    input_merge_mode(MergeFromTree)),
    {Container, Child, ContainerIds} =
        resolve_focus(BaseTree, FS#fullscreen.focused_container,
                      FS#fullscreen.focused_child),
    NewState = State#nit_state{
        user_state = NewUS,
        tree = BaseTree,
        text_view_drag = undefined,
        scrollbar_drag = undefined,
        fullscreen = undefined,
        focused_container = Container,
        focused_child = Child,
        container_ids = ContainerIds,
        prev_screen = undefined
    },
    nit_tty:clear(),
    {noreply, render_diff(NewState)}.

fullscreen_tree(Tree, Id) ->
    case nit_focus:find_element(Tree, Id) of
        undefined -> not_found;
        Element -> {ok, stretch_fullscreen(Element)}
    end.

stretch_fullscreen(#box{} = E) -> E#box{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#panel{} = E) -> E#panel{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#vbox{} = E) -> E#vbox{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#hbox{} = E) -> E#hbox{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#scroll{} = E) -> E#scroll{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#tabs{} = E) -> E#tabs{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#table{} = E) -> E#table{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#list{} = E) -> E#list{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#tree{} = E) -> E#tree{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#text{} = E) -> E#text{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#text_view{} = E) -> E#text_view{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#button{} = E) -> E#button{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#input{} = E) -> E#input{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#header{} = E) -> E#header{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#status_bar{} = E) -> E#status_bar{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#progress_bar{} = E) -> E#progress_bar{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#sparkline{} = E) -> E#sparkline{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(#stat_row{} = E) -> E#stat_row{x = 0, y = 0, width = fill, height = fill};
stretch_fullscreen(Element) -> Element.

%% Switch to a completely different callback module
do_switch(NewModule, Args, State) ->
    try nit_engine:init_focus_state(NewModule, Args) of
        {NewUS, NewTree, ContainerIds, NewContainer, NewChild} ->
            NewState = State#nit_state{
                callback = NewModule,
                user_state = NewUS,
                tree = NewTree,
                text_view_drag = undefined,
                scrollbar_drag = undefined,
                focused_container = NewContainer,
                focused_child = NewChild,
                container_ids = ContainerIds,
                modal = undefined,
                modal_focus = undefined,
                debug_event = undefined,
                fullscreen = undefined,
                prev_screen = undefined  %% Reset screen buffer on switch
            },
            %% Clear screen before rendering new view (different layout may leave garbage)
            nit_tty:clear(),
            FinalState = render_diff(NewState),
            {noreply, FinalState}
    catch
        error:{badmatch, {error, Reason}} ->
            error_logger:error_msg("Failed to switch to ~p: ~p~n", [NewModule, Reason]),
            {noreply, State};
        Class:Reason:Stack ->
            error_logger:error_msg("Crash switching to ~p: ~p:~p~n~p~n",
                                   [NewModule, Class, Reason, Stack]),
            {noreply, State}
    end.

%% Push current view onto stack and switch to new module
do_push(NewModule, Args, State = #nit_state{
        callback = Cb, user_state = US, tree = Tree,
        focused_container = FC, focused_child = FCh,
        container_ids = CIds, nav_stack = Stack}) ->
    SavedTree = case State#nit_state.fullscreen of
        #fullscreen{tree = BaseTree} -> BaseTree;
        undefined -> Tree
    end,
    %% Save current view state to stack
    Entry = #nav_entry{
        callback = Cb,
        user_state = US,
        tree = SavedTree,
        focused_container = FC,
        focused_child = FCh,
        container_ids = CIds
    },
    NewStack = [Entry | Stack],
    %% Switch to new module (reuse do_switch logic but preserve stack)
    try NewModule:init(Args) of
        {ok, NewUS} ->
            NewTree = nit_engine:call_view(NewModule, NewUS, undefined),
            ContainerIds = nit_focus:collect_containers(NewTree),
            NewContainer = case ContainerIds of [C|_] -> C; [] -> undefined end,
            ChildIds = nit_focus:collect_children(NewTree, NewContainer),
            NewChild = case ChildIds of [Ch|_] -> Ch; [] -> undefined end,
            NewState = State#nit_state{
                callback = NewModule,
                user_state = NewUS,
                tree = NewTree,
                text_view_drag = undefined,
                scrollbar_drag = undefined,
                focused_container = NewContainer,
                focused_child = NewChild,
                container_ids = ContainerIds,
                modal = undefined,
                modal_focus = undefined,
                debug_event = undefined,
                fullscreen = undefined,
                nav_stack = NewStack,
                prev_screen = undefined  %% Reset screen buffer on push
            },
            nit_tty:clear(),
            FinalState = render_diff(NewState),
            {noreply, FinalState};
        {error, Reason} ->
            error_logger:error_msg("Failed to push to ~p: ~p~n", [NewModule, Reason]),
            {noreply, State}
    catch
        Class:Reason:Stacktrace ->
            error_logger:error_msg("Crash pushing to ~p: ~p:~p~n~p~n",
                                   [NewModule, Class, Reason, Stacktrace]),
            {noreply, State}
    end.

%% Pop back to previous view from stack
do_pop(State = #nit_state{nav_stack = []}) ->
    %% Nothing to pop - stay on current view
    {noreply, State};
do_pop(State = #nit_state{nav_stack = [Entry | Rest]}) ->
    #nav_entry{
        callback = Cb,
        user_state = US,
        tree = OldTree,
        focused_container = FC,
        focused_child = FCh
    } = Entry,
    %% Re-render the view to get fresh data (e.g., updated process list)
    %% but merge back the saved widget state (e.g., selection, sort, scroll).
    NewTree = nit_tree:merge_state(OldTree, nit_engine:call_view(Cb, US, OldTree)),
    %% Re-collect containers in case the tree structure changed
    ContainerIds = nit_focus:collect_containers(NewTree),
    %% Validate that saved focus is still valid, otherwise pick first
    NewFC = case lists:member(FC, ContainerIds) of
        true -> FC;
        false -> case ContainerIds of [C|_] -> C; [] -> undefined end
    end,
    %% Validate focused child within container
    ChildIds = nit_focus:collect_children(NewTree, NewFC),
    NewFCh = case lists:member(FCh, ChildIds) of
        true -> FCh;
        false -> case ChildIds of [Ch|_] -> Ch; [] -> undefined end
    end,
    NewState = State#nit_state{
        callback = Cb,
        user_state = US,
        tree = NewTree,
        text_view_drag = undefined,
        scrollbar_drag = undefined,
        focused_container = NewFC,
        focused_child = NewFCh,
        container_ids = ContainerIds,
        modal = undefined,
        modal_focus = undefined,
        debug_event = undefined,
        fullscreen = undefined,
        nav_stack = Rest,
        prev_screen = undefined  %% Reset screen buffer on pop
    },
    nit_tty:clear(),
    FinalState = render_diff(NewState),
    {noreply, FinalState}.

forward_event(Event, State) ->
    forward_event(Event, State, undefined).

forward_event(Event, State = #nit_state{callback = Cb, user_state = US}, MergeFromTree) ->
    %% Store event in debug_event for display
    StateWithDebug = State#nit_state{debug_event = Event},
    case call_handler(Cb, {event, Event}, US) of
        {noreply, NewUS} ->
            case MergeFromTree of
                undefined -> do_update(fun(_) -> NewUS end, StateWithDebug);
                _ -> apply_view_update(NewUS, StateWithDebug, MergeFromTree)
            end;
        {unhandled, NewUS} ->
            case MergeFromTree of
                undefined -> do_update(fun(_) -> NewUS end, StateWithDebug);
                _ -> apply_view_update(NewUS, StateWithDebug, MergeFromTree)
            end;
        {fullscreen, Id, NewUS} ->
            enter_fullscreen(Id, NewUS, StateWithDebug, MergeFromTree);
        {toggle_fullscreen, Id, NewUS} ->
            toggle_fullscreen(Id, NewUS, StateWithDebug, MergeFromTree);
        {exit_fullscreen, NewUS} ->
            exit_fullscreen(NewUS, StateWithDebug, MergeFromTree);
        {switch, NewModule, Args} -> do_switch(NewModule, Args, State);
        {push, NewModule, Args} -> do_push(NewModule, Args, State);
        {push, NewModule, Args, NewUS} -> do_push(NewModule, Args, State#nit_state{user_state = NewUS});
        pop -> do_pop(State);
        {modal, Modal, NewUS} ->
            %% Apply pending tree updates (if any), set modal, render.
            Rebuilt = rebuild_view_state(NewUS, StateWithDebug, MergeFromTree),
            {noreply, render_diff(activate_modal(Rebuilt, Modal))};
        {stop, Reason, _NewUS} -> {stop, Reason, StateWithDebug}
    end.

handle_special_result({fullscreen, Id, NewUS}, State, MergeFromTree) ->
    enter_fullscreen(Id, NewUS, State, MergeFromTree);
handle_special_result({toggle_fullscreen, Id, NewUS}, State, MergeFromTree) ->
    toggle_fullscreen(Id, NewUS, State, MergeFromTree);
handle_special_result({exit_fullscreen, NewUS}, State, MergeFromTree) ->
    exit_fullscreen(NewUS, State, MergeFromTree);
handle_special_result(_Other, State, _MergeFromTree) ->
    {noreply, State}.

call_handler(Cb, Event, US) ->
    case erlang:function_exported(Cb, handle_event, 2) of
        true -> Cb:handle_event(Event, US);
        false -> {noreply, US}
    end.

%% Call handler and set debug_event if unhandled
call_handler_with_debug(Cb, Event, US, State) ->
    case erlang:function_exported(Cb, handle_event, 2) of
        true ->
            case Cb:handle_event(Event, US) of
                {unhandled, NewUS} ->
                    {unhandled, NewUS, State#nit_state{debug_event = Event}};
                Other ->
                    {handled, Other, State}
            end;
        false ->
            {unhandled, US, State#nit_state{debug_event = Event}}
    end.

render_tree(Tree, Bounds, FocusedContainer, FocusedChild) ->
    nit_tty:write(nit_render:render_two_level(Tree, Bounds, FocusedContainer, FocusedChild)).

%% The state tree is already stretched when fullscreen; the saved base tree
%% must not consume requests using its inactive layout. A modal likewise owns
%% preparation while the underlying view is inactive.
prepare_render_state(State = #nit_state{tree = Tree, bounds = Bounds,
                                        modal = undefined}, Mode) ->
    State#nit_state{tree = nit_engine:prepare_tree(Tree, Bounds, Mode)};
prepare_render_state(State = #nit_state{modal = Modal, bounds = Bounds}, Mode) ->
    State#nit_state{modal = nit_engine:prepare_tree(Modal, Bounds, Mode)}.

%% Render with differential updates - returns updated state with new screen
%% buffer. Also handles lifecycle callbacks (on_mount/on_unmount).
render_diff(State) ->
    render_prepared_diff(prepare_render_state(State, normal)).

render_prepared_diff(State = #nit_state{tree = Tree, bounds = Bounds,
                               focused_container = Container, focused_child = Child,
                               modal = Modal, modal_focus = MF,
                               prev_screen = PrevScreen,
                               mounted_ids = OldMounted,
                               cursor_visible = CursorVisible}) ->
    #bounds{width = W, height = H} = Bounds,

    %% Collect current element IDs and handle lifecycle
    CurrentElements = collect_elements_with_id(Tree),
    ModalElements = case Modal of
        undefined -> #{};
        _ -> collect_elements_with_id(Modal)
    end,
    AllCurrentElements = maps:merge(CurrentElements, ModalElements),

    %% Detect mounts and unmounts
    NewMounted = handle_lifecycle(OldMounted, AllCurrentElements),

    %% Render options including cursor visibility for blinking cursor support
    RenderOpts = #{cursor_visible => CursorVisible},

    %% Generate ANSI output for current frame. When a modal is active,
    %% focus indicators are driven by the modal's own focus tracking so
    %% buttons/inputs inside the modal can render their focused state.
    AnsiOutput = case Modal of
        undefined ->
            nit_render:render_two_level(Tree, Bounds, Container, Child, RenderOpts);
        _ ->
            {ModalC, ModalCh} = case MF of
                #modal_focus{container = MC, child = MCh} -> {MC, MCh};
                undefined -> {undefined, undefined}
            end,
            [nit_render:render_dimmed(Tree, Bounds, Child),
             nit_render:render_two_level(Modal, Bounds, ModalC, ModalCh, RenderOpts)]
    end,
    case nit_unicode:contains_wide(AnsiOutput) orelse
         nit_focus:visible_text_views(Tree) =/= [] orelse
         nit_focus:visible_text_views(Modal) =/= [] of
        true ->
            %% The screen diff model is cell-based and cannot safely round-trip
            %% grapheme clusters (including narrow combining text). Preserve
            %% the viewer's source-aware rendering on ordinary redraws as well.
            nit_tty:write([<<"\e[2J\e[H">>, AnsiOutput]),
            State#nit_state{prev_screen = undefined, mounted_ids = NewMounted};
        false ->
            %% Build new screen buffer from ANSI output
            NewScreen = nit_screen:from_ansi(AnsiOutput, W, H),
            %% Diff against previous screen and output only changes
            case PrevScreen of
                undefined ->
                    %% First render - output everything
                    nit_tty:write(nit_screen:to_ansi(NewScreen));
                _ ->
                    case nit_screen:get_size(PrevScreen) of
                        {W, H} ->
                            %% Same size - diff render
                            DiffOutput = nit_screen:diff(PrevScreen, NewScreen),
                            case DiffOutput of
                                [] ->
                                    %% No changes - nothing to output
                                    ok;
                                _ ->
                                    nit_tty:write(DiffOutput)
                            end;
                        _ ->
                            %% Size changed - full render
                            nit_tty:write(nit_screen:to_ansi(NewScreen))
                    end
            end,
            %% Return updated state with new screen buffer and mounted elements
            State#nit_state{prev_screen = NewScreen, mounted_ids = NewMounted}
    end.

%%====================================================================
%% Internal: Lifecycle management
%%====================================================================

%% Handle lifecycle transitions - call on_mount for new elements, on_unmount for removed
handle_lifecycle(OldMounted, NewElements) ->
    OldIds = maps:keys(OldMounted),
    NewIds = maps:keys(NewElements),

    %% Elements that were removed (unmounted)
    Unmounted = OldIds -- NewIds,
    lists:foreach(fun(Id) ->
        Element = maps:get(Id, OldMounted),
        call_lifecycle(on_unmount, Element)
    end, Unmounted),

    %% Elements that are new (mounted)
    Mounted = NewIds -- OldIds,
    lists:foreach(fun(Id) ->
        Element = maps:get(Id, NewElements),
        call_lifecycle(on_mount, Element)
    end, Mounted),

    NewElements.

%% Call lifecycle callback if defined
call_lifecycle(on_mount, Element) ->
    case get_lifecycle_callback(Element, on_mount) of
        undefined -> ok;
        Fun when is_function(Fun, 1) ->
            try Fun(Element) catch _:_ -> ok end
    end;
call_lifecycle(on_unmount, Element) ->
    case get_lifecycle_callback(Element, on_unmount) of
        undefined -> ok;
        Fun when is_function(Fun, 1) ->
            try Fun(Element) catch _:_ -> ok end
    end.

%% Extract lifecycle callback from element record
get_lifecycle_callback(Element, CallbackName) when is_tuple(Element) ->
    %% Use record_info to find the callback field position
    %% For now, we'll check common element types that have lifecycle hooks
    try
        case CallbackName of
            on_mount -> element_on_mount(Element);
            on_unmount -> element_on_unmount(Element)
        end
    catch
        _:_ -> undefined
    end;
get_lifecycle_callback(_, _) -> undefined.

%% Get on_mount field from various element types
element_on_mount(#text{on_mount = V}) -> V;
element_on_mount(#text_view{on_mount = V}) -> V;
element_on_mount(#button{on_mount = V}) -> V;
element_on_mount(#input{on_mount = V}) -> V;
element_on_mount(#box{on_mount = V}) -> V;
element_on_mount(#vbox{on_mount = V}) -> V;
element_on_mount(#hbox{on_mount = V}) -> V;
element_on_mount(#panel{on_mount = V}) -> V;
element_on_mount(#table{on_mount = V}) -> V;
element_on_mount(#tabs{on_mount = V}) -> V;
element_on_mount(#tree{on_mount = V}) -> V;
element_on_mount(#progress_bar{on_mount = V}) -> V;
element_on_mount(#sparkline{on_mount = V}) -> V;
element_on_mount(#stat_row{on_mount = V}) -> V;
element_on_mount(#status_bar{on_mount = V}) -> V;
element_on_mount(#header{on_mount = V}) -> V;
element_on_mount(_) -> undefined.

%% Get on_unmount field from various element types
element_on_unmount(#text{on_unmount = V}) -> V;
element_on_unmount(#text_view{on_unmount = V}) -> V;
element_on_unmount(#button{on_unmount = V}) -> V;
element_on_unmount(#input{on_unmount = V}) -> V;
element_on_unmount(#box{on_unmount = V}) -> V;
element_on_unmount(#vbox{on_unmount = V}) -> V;
element_on_unmount(#hbox{on_unmount = V}) -> V;
element_on_unmount(#panel{on_unmount = V}) -> V;
element_on_unmount(#table{on_unmount = V}) -> V;
element_on_unmount(#tabs{on_unmount = V}) -> V;
element_on_unmount(#tree{on_unmount = V}) -> V;
element_on_unmount(#progress_bar{on_unmount = V}) -> V;
element_on_unmount(#sparkline{on_unmount = V}) -> V;
element_on_unmount(#stat_row{on_unmount = V}) -> V;
element_on_unmount(#status_bar{on_unmount = V}) -> V;
element_on_unmount(#header{on_unmount = V}) -> V;
element_on_unmount(_) -> undefined.

%% Collect all elements with IDs from the tree
collect_elements_with_id(Tree) ->
    collect_elements_with_id(Tree, #{}).

collect_elements_with_id(Element, Acc) when is_tuple(Element) ->
    %% Check if element has an id field (not undefined)
    Id = get_element_id(Element),
    NewAcc = case Id of
        undefined -> Acc;
        _ -> maps:put(Id, Element, Acc)
    end,
    %% Recurse into children
    Children = get_children(Element),
    lists:foldl(fun(Child, A) -> collect_elements_with_id(Child, A) end, NewAcc, Children);
collect_elements_with_id(_, Acc) ->
    Acc.

%% Get id from element (returns undefined if no id)
get_element_id(#text{id = Id}) -> Id;
get_element_id(#text_view{id = Id}) -> Id;
get_element_id(#button{id = Id}) -> Id;
get_element_id(#input{id = Id}) -> Id;
get_element_id(#box{id = Id}) -> Id;
get_element_id(#vbox{id = Id}) -> Id;
get_element_id(#hbox{id = Id}) -> Id;
get_element_id(#panel{id = Id}) -> Id;
get_element_id(#table{id = Id}) -> Id;
get_element_id(#tabs{id = Id}) -> Id;
get_element_id(#tree{id = Id}) -> Id;
get_element_id(#progress_bar{id = Id}) -> Id;
get_element_id(#sparkline{id = Id}) -> Id;
get_element_id(#stat_row{id = Id}) -> Id;
get_element_id(#status_bar{id = Id}) -> Id;
get_element_id(#header{id = Id}) -> Id;
get_element_id(_) -> undefined.

%% Get children from element (for tree traversal)
get_children(#box{children = C}) -> C;
get_children(#vbox{children = C}) -> C;
get_children(#hbox{children = C}) -> C;
get_children(#panel{children = C}) -> C;
get_children(#tabs{tabs = Tabs}) ->
    %% Extract content from all tabs
    lists:flatmap(fun(#tab{content = Content}) -> Content end, Tabs);
get_children(#tree{}) -> [];  %% tree_nodes are not element records
get_children(_) -> [].

%%====================================================================
%% Internal: Cursor blink timer management
%%====================================================================

%% Update cursor blink timer based on whether the focused element is an input.
%% Starts timer when focusing an input, stops when leaving input.
-spec update_cursor_timer(#nit_state{}) -> #nit_state{}.
update_cursor_timer(State = #nit_state{cursor_timer = OldTimer}) ->
    {Tree, _FC, FocusedChild, _Ids, _Where} = active_focus(State),
    FocusedElement = nit_focus:find_element(Tree, FocusedChild),
    IsInput = is_record(FocusedElement, input),
    case {IsInput, OldTimer} of
        {true, undefined} ->
            %% Focusing on input, no timer running - start it
            Timer = erlang:send_after(500, self(), cursor_blink),
            State#nit_state{cursor_visible = true, cursor_timer = Timer};
        {false, undefined} ->
            %% Not an input, no timer - nothing to do
            State;
        {true, _} ->
            %% Focusing on input, timer already running - reset visibility
            State#nit_state{cursor_visible = true};
        {false, _} ->
            %% Not an input but timer running - stop it
            erlang:cancel_timer(OldTimer),
            State#nit_state{cursor_visible = true, cursor_timer = undefined}
    end.


handle_shortcut_click(Key, State) ->
    {Tree, FC, Ch, _Ids, _Where} = active_focus(State),
    case nit_focus:text_view_target(Tree, FC, Ch) of
        #text_view{} ->
            case nit_shortcuts:parse(Key) of
                btab -> route_input({key, btab}, State);
                undefined -> {noreply, State};
                Event -> route_input(Event, State)
            end;
        _ -> handle_legacy_shortcut_click(Key, State)
    end.

handle_legacy_shortcut_click(Key, State) ->
    case nit_shortcuts:parse(Key) of
        enter -> handle_activate(State);
        {char, 32} -> handle_char_input(32, State);
        tab -> handle_focus_next(State);
        btab -> handle_focus_prev(State);
        escape -> handle_input(escape, State);
        {key, up} -> handle_arrow(up, State);
        {key, down} -> handle_arrow(down, State);
        {key, left} -> handle_arrow(left, State);
        {key, right} -> handle_arrow(right, State);
        Event when Event =/= undefined -> forward_event(Event, State);
        undefined -> {noreply, State}
    end.

maybe_cancel_timer(undefined) ->
    ok;
maybe_cancel_timer(Timer) ->
    erlang:cancel_timer(Timer),
    ok.

-ifdef(TEST).
rebuild_for_test(Callback, NewUS, OldTree, MergeFromTree) ->
    State = #nit_state{callback = Callback, tree = OldTree, bounds = #bounds{}},
    Rebuilt = rebuild_view_state(NewUS, State, MergeFromTree),
    Prepared = prepare_render_state(Rebuilt, normal),
    Prepared#nit_state.tree.

input_for_test(Callback, US, Tree, Modal, Event) ->
    input_sequence_for_test(Callback, US, Tree, Modal, [Event]).

input_sequence_for_test(Callback, US, Tree, Modal, Events) ->
    input_sequence_for_test(Callback, US, Tree, Modal, Events, #{}).

input_sequence_for_test(Callback, US, Tree, Modal, Events, Opts) ->
    {Container, Child, ContainerIds} = resolve_focus(Tree, undefined, undefined),
    State = #nit_state{
        callback = Callback, user_state = US, tree = Tree,
        bounds = maps:get(bounds, Opts, #bounds{}),
        clipboard_copy = maps:get(clipboard_copy, Opts, fun nit_clipboard:copy/1),
        focused_container = Container, focused_child = Child,
        container_ids = ContainerIds,
        modal = Modal, modal_focus = init_modal_focus(Modal)
    },
    NewState = lists:foldl(fun input_step_for_test/2, State, Events),
    maybe_cancel_timer(NewState#nit_state.cursor_timer),
    maybe_cancel_timer(NewState#nit_state.refresh_timer),
    {NewState#nit_state.user_state, NewState#nit_state.tree, NewState#nit_state.modal}.

input_step_for_test({test_cast, Message}, State) ->
    {noreply, NextState} = handle_cast(Message, State),
    NextState;
input_step_for_test({test_info, Message}, State) ->
    {noreply, NextState} = handle_info(Message, State),
    NextState;
input_step_for_test(Event, State) ->
    {noreply, NextState} = handle_info({input, Event}, State),
    NextState.
-endif.
