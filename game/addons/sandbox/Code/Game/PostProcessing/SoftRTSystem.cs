using Sandbox.UI;

/// <summary>
/// Owns SoftRT outside the Q menu: auto-creates an infinite post-process volume with the
/// <see cref="SoftRT"/> effect plus a standalone floating real-time control window toggled via <c>'</c>
/// or the <c>softrt_ui</c> console command.
/// </summary>
public sealed class SoftRTSystem : GameObjectSystem<SoftRTSystem>, ISceneStartup
{
	GameObject _host;
	GameObject _effectGo;
	SoftRT _effect;
	SoftRTWindow _window;
	bool _keyWasDown;
	bool _loggedHint;

	public SoftRT Effect => _effect.IsValid() ? _effect : null;
	public SoftRTWindow Window => _window.IsValid() ? _window : null;
	public bool IsWindowOpen => _window.IsValid() && _window.IsOpen;

	public SoftRTSystem( Scene scene ) : base( scene )
	{
		Listen( Stage.StartUpdate, 50, Tick, "SoftRT system tick" );
	}

	void ISceneStartup.OnHostInitialize()
	{
		EnsureHost();
	}

	void Tick()
	{
		if ( !Scene.IsValid() || Scene.IsEditor || Application.IsDedicatedServer )
			return;

		EnsureHost();

		bool keyDown = Input.Keyboard.Down( "'" );
		if ( keyDown && !_keyWasDown && Sandbox.UI.InputFocus.Current is null )
			ToggleWindow();
		_keyWasDown = keyDown;
	}

	public void EnsureHost()
	{
		if ( !Scene.IsValid() || Scene.IsEditor || Application.IsDedicatedServer )
			return;

		if ( !_host.IsValid() )
		{
			_host = new GameObject( Scene, true, "SoftRT_Host" );
			_host.Flags |= GameObjectFlags.NotNetworked | GameObjectFlags.NotSaved | GameObjectFlags.Hidden;

			var volume = _host.Components.Create<PostProcessVolume>();
			volume.SceneVolume = new Sandbox.Volumes.SceneVolume { Type = Sandbox.Volumes.SceneVolume.VolumeTypes.Infinite };
			volume.Priority = int.MaxValue;

			var screen = _host.Components.Create<ScreenPanel>();
			screen.HideInScreenshots = true;
			screen.ZIndex = 1200;

			_window = _host.Components.Create<SoftRTWindow>();
		}

		if ( !_effectGo.IsValid() )
		{
			_effectGo = new GameObject( _host, true, "SoftRT_Effect" );
			_effectGo.Flags |= GameObjectFlags.NotNetworked | GameObjectFlags.NotSaved | GameObjectFlags.Hidden;
			_effect = _effectGo.Components.Create<SoftRT>();
			_effectGo.Enabled = true;

			if ( !_loggedHint )
			{
				_loggedHint = true;
				Log.Info( "[SoftRT] Ready — press ' or run 'softrt_ui' to toggle the floating SoftRT window." );
			}
		}
	}

	public void SetWindowOpen( bool open )
	{
		EnsureHost();
		if ( _window.IsValid() )
			_window.IsOpen = open;
	}

	public void ToggleWindow()
	{
		EnsureHost();
		if ( _window.IsValid() )
			_window.IsOpen = !_window.IsOpen;
	}

	public void SetEffectEnabled( bool enabled )
	{
		EnsureHost();
		if ( _effectGo.IsValid() )
			_effectGo.Enabled = enabled;
	}

	public bool IsEffectEnabled => _effectGo.IsValid() && _effectGo.Enabled;

	[ConCmd( "softrt_ui", Help = "Toggle the floating SoftRT real-time tuning window." )]
	public static void ToggleUiCommand()
	{
		if ( Game.ActiveScene?.GetSystem<SoftRTSystem>() is { } sys )
			sys.ToggleWindow();
	}

	[ConCmd( "softrt_toggle", Help = "Toggle SoftRT ray-traced lighting on/off." )]
	public static void ToggleEffectCommand()
	{
		if ( Game.ActiveScene?.GetSystem<SoftRTSystem>() is { } sys )
			sys.SetEffectEnabled( !sys.IsEffectEnabled );
	}
}
