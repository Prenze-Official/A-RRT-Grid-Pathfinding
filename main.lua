---

-- // Stopped working on this 

local Pathfinder = {}
Pathfinder.__index = Pathfinder
---

-- Services
local CollectionService = game:GetService("CollectionService")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
---

-- Check if this script is running as a descendant of an Actor
local function IsActorDescendant()
	local currentScript = script
	while currentScript do
		if currentScript:IsA("Actor") then
			return true
		end
		currentScript = currentScript.Parent
	end
	return false
end

-- Store the result for reuse
local IS_ACTOR_DESCENDANT = IsActorDescendant()
---

-- Default configuration, can be overridden by the constructor
local DEFAULT_CONFIG = {
	---
	RrtIterations = 200,
	StepSize = 15,
	ExplorationRadius = 100,
	MoveSpeed = 16,
	TurnSpeed = 5,
	TurnAcceleration = 20, -- How quickly the turn speed ramps up. Higher is faster.
	NpcSize = Vector3.new(4, 6, 2), -- Width, Height, Depth
	WanderPauseTime = 2,
	GoalBias = 0.1,
	ForceMoveMaxNodes = 5000, -- Safety limit for unbounded ForceMoveTo search
	AvoidanceLookahead = 12,
	StuckTimeThreshold = 2, -- Seconds to wait before triggering the global pathfinder to get unstuck
	Animations = {}, -- Example: { Walk = AnimationObject, Idle = AnimationObject }
	Debug = true,
	Visualize = true,
	---
}
---

--====================--
--  CONSTRUCTOR
--====================--

function Pathfinder.new(NpcModel, UserConfig)
	---
	local self = setmetatable({}, Pathfinder)
	---

	--// Setup Instance Properties
	self.NpcModel = NpcModel
	self.ActorController = NpcModel:WaitForChild("ActorController")
	self.RootPart = NpcModel:WaitForChild("HumanoidRootPart")
	self.Box = NpcModel:WaitForChild("Box")
	self.Animator = NpcModel:WaitForChild("AnimationController"):WaitForChild("Animator")

	self.IsMoving = false
	self.IsWandering = false
	self.CurrentTaskType = nil -- Tracks the type of the active task
	self.ActiveCoroutine = nil
	self.Connections = {}
	self.AnimationTracks = {}
	self.CurrentTurnSpeed = 0
	self.IsActorDescendant = IS_ACTOR_DESCENDANT -- Store for instance use
	---

	--// Combine user config with defaults
	self.Config = table.clone(DEFAULT_CONFIG)
	if UserConfig then
		---
		for key, value in pairs(UserConfig) do
			---
			if type(value) == "table" and self.Config[key] then
				---
				for k, v in pairs(value) do self.Config[key][k] = v end
				---
			else
				---
				self.Config[key] = value
				---
			end
			---
		end
		---
	end
	---

	--// Setup Animations
	self:_LoadAnimations()
	---

	--// Setup Visualization
	if self.Config.Debug and self.Config.Visualize then
		self:_SetupVisualization()
	end
	---

	self:_PlayAnimation("Idle") -- Start in an idle state
	self:_DebugPrint("Pathfinder initialized. Actor descendant:", self.IsActorDescendant)
	---
	return self
	---
end
---

--====================--
--  PUBLIC METHODS
--====================--

function Pathfinder:Wander(ShouldWander)
	---
	if ShouldWander == self.IsWandering then return end
	---
	self:ForceStop()
	---
	self.IsWandering = ShouldWander
	self.CurrentTaskType = if ShouldWander then "Wander" else nil
	---
	if self.IsWandering then
		---
		self:_DebugPrint("Started wandering.")
		self.ActiveCoroutine = coroutine.create(function()
			---
			while self.IsWandering do
				---
				self:_ExecuteWanderCycle()
				if self.IsWandering then
					task.wait(self.Config.WanderPauseTime)
				end
				---
			end
		end)
		---
		coroutine.resume(self.ActiveCoroutine)
		---
	else
		---
		self:_DebugPrint("Stopped wandering.")
		---
	end
	---
end
---

function Pathfinder:MoveTo(GoalPosition)
	---
	self:ForceStop()
	---
	self.IsMoving = true
	self.CurrentTaskType = "MoveTo"
	self:_DebugPrint("Moving to", GoalPosition)
	---
	self.ActiveCoroutine = coroutine.create(function()
		---
		self:_PlayAnimation("Walk")
		self:_ExecuteMoveTo(GoalPosition)
		---
	end)
	---
	coroutine.resume(self.ActiveCoroutine)
	---
end
---

function Pathfinder:ForceMoveTo(GoalPosition)
	---
	self:ForceStop()
	---
	self.IsMoving = true
	self.CurrentTaskType = "ForceMoveTo"
	self:_DebugPrint("Force moving towards", GoalPosition)
	---
	self.ActiveCoroutine = coroutine.create(function()
		---
		self:_ExecuteForceMoveTo(GoalPosition)
		---
	end)
	---
	coroutine.resume(self.ActiveCoroutine)
	---
end
---

function Pathfinder:MoveToNoDetection(Path)
	---
	if not Path or #Path == 0 then
		warn("MoveToNoDetection called with an invalid or empty path.")
		return
	end
	---
	self:ForceStop()
	---
	self.IsMoving = true
	self.CurrentTaskType = "MoveToNoDetection"
	self:_DebugPrint("Moving along pre-defined path of", #Path, "waypoints.")
	---
	self.ActiveCoroutine = coroutine.create(function()
		---
		self:_ClearVisualization()
		self:_MoveAlongPath(Path)
		self.IsMoving = false
		self:_DebugPrint("NPC has arrived at the end of the pre-defined path.")
		self:_SendCompletionMessage("Success")
		self.CurrentTaskType = nil
		---
	end)
	---
	coroutine.resume(self.ActiveCoroutine)
	---
end
---
function Pathfinder:Follow(BasePart)
	if not BasePart then
		warn("Follow called with nothing to follow.")
		return
	end

	-- Stop any previous movement
	self:ForceStop()

	self.IsMoving = true
	self.CurrentTaskType = "Follow"
	local FollowDist = self.Config.FollowDistance
	local TargetModel = BasePart
	while TargetModel and TargetModel.Parent and not TargetModel:IsA("Model") do
		TargetModel = TargetModel.Parent
	end
	if TargetModel == workspace then TargetModel = nil end

	self.ActiveCoroutine = coroutine.create(function()
		local FollowState = "DirectPursuit"
		local StuckTimer = 0
		local LostVisualTimer = 0
		local LostVisualThreshold = 3 -- seconds before stopping
		local LastPosition = self.RootPart.Position

		while self.IsMoving and self.CurrentTaskType == "Follow" and BasePart and BasePart.Parent do
			local DeltaTime = RunService.Heartbeat:Wait()
			local CurrentPos = self.RootPart.Position
			local TargetPos = BasePart.Position

			-- Check line of sight
			if self:_HasLineOfSight(BasePart) then
				LostVisualTimer = 0
			else
				LostVisualTimer += DeltaTime
				if LostVisualTimer >= LostVisualThreshold then
					self.IsMoving = false
					---
					self:_SendCompletionMessage("Cancelled")
					break
				end
			end

			-- Clear selective visualization
			if self.Config.Debug and self.Config.Visualize then
				for _, child in ipairs(self.VizFolder:GetChildren()) do
					if child.Name == "Connection" or child.Name == "ImmediateTarget" then
						child:Destroy()
					end
				end
			end

			if FollowState == "DirectPursuit" then
				-- Already close enough
				if (CurrentPos - TargetPos).Magnitude <= FollowDist then
					self:_PlayAnimation("Idle")
					self.CurrentTurnSpeed = 0
					continue
				end

				self:_PlayAnimation("Walk")
				local ImmediateTarget = self:_GetAvoidanceAdjustedTarget(TargetPos, TargetModel)
				self:_CreateVisualNode(ImmediateTarget, Color3.fromRGB(0, 255, 255), "ImmediateTarget")
				self:_MoveAndTurnTowards(ImmediateTarget, DeltaTime)

				-- Stuck detection
				if (CurrentPos - LastPosition).Magnitude < 0.5 then
					StuckTimer += DeltaTime
				else
					StuckTimer = 0
					LastPosition = CurrentPos
				end

				if StuckTimer >= self.Config.StuckTimeThreshold then
					self:_DebugPrint("Stuck! Switching to pathfinding...")
					FollowState = "PathfindingToUnstick"
					self:_ClearVisualization()
				end

			elseif FollowState == "PathfindingToUnstick" then
				self:_PlayAnimation("Walk")
				local RrtTree = self:_BuildRRT(CurrentPos, TargetPos, true)
				local GoalNode = self:_FindNearestNode(RrtTree, TargetPos)

				if GoalNode then
					local TempPath = self:_FindAStarPath(RrtTree, RrtTree[1], GoalNode, true)
					if TempPath and #TempPath > 1 then
						self:_DebugPrint("Following path to get unstuck...")

						for _, Waypoint in ipairs(TempPath) do
							if not self.IsMoving then break end

							self:_CreateVisualNode(Waypoint, Color3.fromRGB(255, 255, 0), "UnstickWaypoint")
							local LOSClearTime = 0
							local LOSRequiredTime = 0.25 -- seconds
							local MinPathDistance = 5

							while self.IsMoving and (self.RootPart.Position - Waypoint).Magnitude > MinPathDistance do
								local DT = RunService.Heartbeat:Wait()
								self:_MoveAndTurnTowards(Waypoint, DT)

								-- Persistent LOS for waypoint exit
								if self:_HasLineOfSight(BasePart) then
									LOSClearTime += DT
									if LOSClearTime >= LOSRequiredTime then
										self:_DebugPrint("Regained line of sight! Switching back to direct pursuit.")
										break
									end
								else
									LOSClearTime = 0
								end

								-- // Global lost visual check
								if not self:_HasLineOfSight(BasePart) then
									---
									LostVisualTimer += DT
									if LostVisualTimer >= LostVisualThreshold then
										---
										self.IsMoving = false
										---
										break
										---
									end
									---
								else
									---
									LostVisualTimer = 0
									---
								end
								---
							end
							---
							if LOSClearTime >= LOSRequiredTime or not self.IsMoving then break end
						end
					else
						self:_DebugPrint("Could not find a path to get unstuck. Retrying...")
						task.wait(1)
					end
				end

				FollowState = "DirectPursuit"
				StuckTimer = 0
				self:_ClearVisualization()
			end
		end

		self:_PlayAnimation("Idle")
		self:_ClearVisualization()
	end)

	coroutine.resume(self.ActiveCoroutine)
end


---

function Pathfinder:ForceStop()
	---
	if self.ActiveCoroutine then
		---
		coroutine.close(self.ActiveCoroutine)
		self.ActiveCoroutine = nil
		---
	end
	---
	if self.IsMoving or self.IsWandering then
		self:_SendCompletionMessage("Cancelled")
	end
	---
	self.IsMoving = false
	self.IsWandering = false
	self.CurrentTaskType = nil -- Clear the task type on stop
	self.CurrentTurnSpeed = 0
	self:_PlayAnimation("Idle")
	---
	self:_DebugPrint("Movement forced to stop.")
	---
end
---

function Pathfinder:Destroy()
	---
	print("Destroying Pathfinder for:", self.NpcModel.Name)
	self:ForceStop()
	---

	for _, Connection in ipairs(self.Connections) do
		---
		Connection:Disconnect()
		---
	end
	table.clear(self.Connections)
	---

	for _, Track in pairs(self.AnimationTracks) do
		---
		Track:Destroy()
		---
	end
	table.clear(self.AnimationTracks)
	---

	if self.VizFolder and self.VizFolder.Parent then
		---
		self.VizFolder:Destroy()
		---
	end
	---

	for k in pairs(self) do
		---
		self[k] = nil
		---
	end
	---

	setmetatable(self, nil)
	---
end
---

--====================--
--  PRIVATE METHODS
--====================--

--// THREADING HELPER METHODS
---
function Pathfinder:_Desynchronize()
	---
	if self.IsActorDescendant then
		task.desynchronize()
	end
	---
end
---

function Pathfinder:_Synchronize()
	---
	if self.IsActorDescendant then
		task.synchronize()
	end
	---
end
---

--// CORE LOGIC
---
function Pathfinder:_ExecuteWanderCycle()
	---
	self:_ClearVisualization()
	local StartPosition = self.RootPart.Position
	---

	self:_DebugPrint("RRT: Exploring environment...")
	local RrtTree = self:_BuildRRT(StartPosition)
	self:_DebugPrint("RRT: Exploration complete. Found " .. #RrtTree .. " nodes.")
	---

	if #RrtTree > 1 and self.IsWandering then
		---
		local GoalNode = RrtTree[math.random(2, #RrtTree)]
		self:_CreateVisualNode(GoalNode.position, Color3.fromRGB(255, 0, 255), "WanderGoal")
		---

		self:_DebugPrint("A*: Calculating path...")
		local StartNode = RrtTree[1]
		local Path = self:_FindAStarPath(RrtTree, StartNode, GoalNode)
		---

		if Path and #Path > 1 and self.IsWandering then
			---
			self:_PlayAnimation("Walk")	
			---
			self:_DebugPrint("A*: Path found! Moving...")
			self.IsMoving = true
			self:_MoveAlongPath(Path)
			self.IsMoving = false
			self:_DebugPrint("NPC has arrived at destination.")
			self:_SendCompletionMessage("Success", { OriginalGoal = GoalNode.position })
			---
			self.AnimationTracks["Walk"]:Stop(.25)
			self:_PlayAnimation("Idle")
			---
		else
			self:_DebugPrint("A*: Could not find a path.")
			self:_PlayAnimation("Idle")
			self:_SendCompletionMessage("Failure", { Reason = "NoPathFound", OriginalGoal = GoalNode and GoalNode.position })
		end
		---
	else
		self:_DebugPrint("RRT: Could not find any walkable paths.")
		self:_PlayAnimation("Idle")
		self:_SendCompletionMessage("Failure", { Reason = "RRTFailed" })
	end
	---
end
---

function Pathfinder:_ExecuteMoveTo(GoalPosition)
	---
	self:_ClearVisualization()
	local StartPosition = self.RootPart.Position
	---

	self:_DebugPrint("RRT: Exploring towards goal...")
	local RrtTree = self:_BuildRRT(StartPosition, GoalPosition)
	---

	if not self.IsMoving then return end
	---

	local GoalNode = self:_FindNearestNode(RrtTree, GoalPosition)
	---

	if GoalNode then
		---
		self:_CreateVisualNode(GoalPosition, Color3.fromRGB(255, 165, 0), "RequestedGoal")
		self:_CreateVisualNode(GoalNode.position, Color3.fromRGB(255, 0, 255), "BestEffortGoalNode")
		---

		self:_DebugPrint("A*: Calculating path...")
		local StartNode = RrtTree[1]
		local Path = self:_FindAStarPath(RrtTree, StartNode, GoalNode)
		---

		if Path and #Path > 0 and self.IsMoving then
			self:_DebugPrint("A*: Path found! Moving...")
			self:_MoveAlongPath(Path)
			self:_DebugPrint("NPC has arrived near destination.")
			self:_SendCompletionMessage("Success", { OriginalGoal = GoalPosition })
		else
			self:_DebugPrint("A*: Could not find a path to the destination.")
			self:_PlayAnimation("Idle")
			self:_SendCompletionMessage("Failure", { Reason = "NoPathFound", OriginalGoal = GoalPosition })
		end
		---
	else
		self:_DebugPrint("RRT: Could not build a tree.")
		self:_PlayAnimation("Idle")
		self:_SendCompletionMessage("Failure", { Reason = "RRTFailed", OriginalGoal = GoalPosition })
	end
	---

	self.IsMoving = false
	self.CurrentTaskType = nil -- Clear task type on completion
	---
end
---

function Pathfinder:_ExecuteForceMoveTo(GoalPosition)
	---
	self:_ClearVisualization()
	local StartPosition = self.RootPart.Position
	---

	self:_DebugPrint("RRT: Force exploring towards goal (unbounded)...")
	local RrtTree = self:_BuildRRT_Unbounded(StartPosition, GoalPosition)
	---

	if not self.IsMoving then return end
	---

	local GoalNode = self:_FindNearestNode(RrtTree, GoalPosition)
	---

	if GoalNode and (GoalNode.position - GoalPosition).Magnitude < self.Config.StepSize then
		---
		self:_CreateVisualNode(GoalPosition, Color3.fromRGB(255, 165, 0), "ForcedGoal")
		self:_CreateVisualNode(GoalNode.position, Color3.fromRGB(255, 0, 255), "FinalGoalNode")
		---

		self:_DebugPrint("A*: Calculating path to forced destination...")
		local StartNode = RrtTree[1]
		local Path = self:_FindAStarPath(RrtTree, StartNode, GoalNode)
		---

		if Path and #Path > 0 and self.IsMoving then
			self:_DebugPrint("A*: Path found! Forcing move...")
			self:_MoveAlongPath(Path)
			self:_DebugPrint("NPC has arrived at forced destination.")
			self:_SendCompletionMessage("Success", { OriginalGoal = GoalPosition })
		else
			self:_DebugPrint("A*: Could not find a path to the forced destination.")
			self:_PlayAnimation("Idle")
			self:_SendCompletionMessage("Failure", { Reason = "NoPathFound", OriginalGoal = GoalPosition })
		end
		---
	else
		self:_DebugPrint("RRT: Could not find a direct path to the forced destination.")
		if GoalNode then
			self:_CreateVisualNode(GoalPosition, Color3.fromRGB(255, 165, 0), "ForcedGoal_Unreachable")
			self:_CreateVisualNode(GoalNode.position, Color3.fromRGB(255, 0, 0), "ClosestNode_Rejected")
		end
		self:_PlayAnimation("Idle")
		self:_SendCompletionMessage("Failure", { Reason = "DestinationUnreachable", OriginalGoal = GoalPosition })
	end
	---

	self.IsMoving = false
	self.CurrentTaskType = nil -- Clear task type on completion
	---
end
---

--// MOVEMENT
---
function Pathfinder:_MoveAndTurnTowards(TargetPosition, DeltaTime)
	local CurrentPos = self.RootPart.Position
	local RawDirection = (Vector3.new(TargetPosition.X, CurrentPos.Y, TargetPosition.Z) - CurrentPos)
	local DistanceToTarget = RawDirection.Magnitude

	-- If we are far enough away to need movement
	if DistanceToTarget > 0.1 then
		-- Gradually accelerate turning
		self.CurrentTurnSpeed = math.min(self.Config.TurnSpeed, self.CurrentTurnSpeed + self.Config.TurnAcceleration * DeltaTime)

		local Direction = RawDirection.Unit
		local TargetLookCFrame = CFrame.lookAt(CurrentPos, CurrentPos + Direction)
		local TurnAlpha = self.CurrentTurnSpeed * DeltaTime
		self.RootPart.CFrame = self.RootPart.CFrame:Lerp(TargetLookCFrame, TurnAlpha)

		-- Move forward, slowing down if not facing the target
		local FacingRatio = self.RootPart.CFrame.LookVector:Dot(Direction)
		local SpeedMultiplier = math.max(0, FacingRatio) -- Prevents moving backward

		local MoveDistance = self.Config.MoveSpeed * SpeedMultiplier * DeltaTime
		local ClampedMoveDistance = math.min(MoveDistance, DistanceToTarget) -- Prevents overshooting

		self.RootPart.CFrame += self.RootPart.CFrame.LookVector * ClampedMoveDistance
	else
		-- If we are very close, decelerate turning
		self.CurrentTurnSpeed = math.max(0, self.CurrentTurnSpeed - self.Config.TurnAcceleration * DeltaTime)
	end
end
---
function Pathfinder:_MoveAlongPath(Path)
	---
	for _, TargetWaypoint in ipairs(Path) do
		---
		if not self.IsMoving and not self.IsWandering then break end
		---

		self:_CreateVisualNode(TargetWaypoint, Color3.fromRGB(255, 255, 255), "Waypoint")
		---

		while self.RootPart and (self.RootPart.Position - TargetWaypoint).Magnitude > 5 do
			---
			if not self.IsMoving and not self.IsWandering then
				return
			end
			---
			local DeltaTime = RunService.Heartbeat:Wait()
			self:_MoveAndTurnTowards(TargetWaypoint, DeltaTime)
			---
		end
		---
	end
	---
	self.CurrentTurnSpeed = 0 -- Reset turn speed when path is complete
	---
end
---

---
--// STEERING & AVOIDANCE
---
function Pathfinder:_GetAvoidanceAdjustedTarget(IntendedTarget, TargetModelToIgnore) -- [FIX] Added TargetModelToIgnore parameter
	---
	local CurrentPos = self.RootPart.Position
	local IdealDirection = (IntendedTarget - CurrentPos).Unit
	---

	-- [FIX] Build a dynamic ignore list for the cast
	local IgnoreList = {self.NpcModel, self.VizFolder, workspace.Characters}
	if TargetModelToIgnore then
		table.insert(IgnoreList, TargetModelToIgnore)
	end
	for _, item in ipairs(CollectionService:GetTagged("Blacklist")) do
		table.insert(IgnoreList, item)
	end

	local Params = RaycastParams.new()
	Params.FilterType = Enum.RaycastFilterType.Exclude
	Params.FilterDescendantsInstances = IgnoreList
	---

	-- Cast straight ahead
	local MainCastResult = workspace:Blockcast(self.RootPart.CFrame, self.Config.NpcSize, IdealDirection * self.Config.AvoidanceLookahead, Params)
	self:_CreateVisualConnection(CurrentPos, CurrentPos + IdealDirection * self.Config.AvoidanceLookahead, if MainCastResult then Color3.fromRGB(255, 100, 0) else Color3.fromRGB(0, 255, 100))
	---

	if not MainCastResult then
		-- Path is clear, no adjustment needed.
		return IntendedTarget
	end
	---

	-- (The rest of the function remains exactly the same...)
	self:_DebugPrint("Path blocked, checking whiskers...")
	local WhiskerAngle = math.rad(45) -- 45 degrees
	---

	local RightWhiskerDir = CFrame.Angles(0, -WhiskerAngle, 0):VectorToWorldSpace(IdealDirection)
	local LeftWhiskerDir = CFrame.Angles(0, WhiskerAngle, 0):VectorToWorldSpace(IdealDirection)
	local BehindWhiskerDir = CFrame.Angles(0, math.pi, 0):VectorToWorldSpace(IdealDirection) -- 180° behind
	---

	---
	local RightCastResult = workspace:Blockcast(self.RootPart.CFrame, self.Config.NpcSize, RightWhiskerDir * self.Config.AvoidanceLookahead, Params)
	local LeftCastResult = workspace:Blockcast(self.RootPart.CFrame, self.Config.NpcSize, LeftWhiskerDir * self.Config.AvoidanceLookahead, Params)
	---
	local BehindCastResult = workspace:Blockcast(self.RootPart.CFrame, self.Config.NpcSize, BehindWhiskerDir * self.Config.AvoidanceLookahead, Params)
	---
	
	---
	self:_CreateVisualConnection(CurrentPos, CurrentPos + RightWhiskerDir * self.Config.AvoidanceLookahead, if RightCastResult then Color3.fromRGB(255, 0, 0) else Color3.fromRGB(0, 150, 255))
	self:_CreateVisualConnection(CurrentPos, CurrentPos + LeftWhiskerDir * self.Config.AvoidanceLookahead, if LeftCastResult then Color3.fromRGB(255, 0, 0) else Color3.fromRGB(0, 150, 255))
	---

	if not RightCastResult and not LeftCastResult then
		-- Both sides clear, prefer forward
		return CurrentPos + RightWhiskerDir * self.Config.AvoidanceLookahead
	elseif not RightCastResult then
		return CurrentPos + RightWhiskerDir * self.Config.AvoidanceLookahead
	elseif not LeftCastResult then
		return CurrentPos + LeftWhiskerDir * self.Config.AvoidanceLookahead
	elseif not BehindCastResult then
		-- If both left and right are blocked, try moving backward
		return CurrentPos + BehindWhiskerDir * self.Config.AvoidanceLookahead
	else
		-- All directions blocked, slide along obstacle
		local SlideDirection = IdealDirection:Cross(MainCastResult.Normal).Unit
		return CurrentPos + SlideDirection * self.Config.AvoidanceLookahead
	end
	---
end
---
---

--// RRT & A* ALGORITHMS
---
function Pathfinder:_BuildRRT(StartPosition, GoalPosition, ForceBuild)
	---
	self:_Desynchronize()
	---

	local Tree = {}
	local RootNode = { position = StartPosition, parent = nil, neighbors = {} }
	table.insert(Tree, RootNode)
	self:_CreateVisualNode(StartPosition, Color3.fromRGB(255, 255, 0), "StartNode")
	---

	for i = 1, self.Config.RrtIterations do
		---
		if not ForceBuild and not self.IsMoving and not self.IsWandering then break end
		---
		local RandomPoint
		if GoalPosition and math.random() < self.Config.GoalBias then
			RandomPoint = GoalPosition
		else
			RandomPoint = StartPosition + Vector3.new(
				math.random(-self.Config.ExplorationRadius, self.Config.ExplorationRadius),
				0,
				math.random(-self.Config.ExplorationRadius, self.Config.ExplorationRadius)
			)
		end
		---

		local NearestNode = self:_FindNearestNode(Tree, RandomPoint)
		---

		if NearestNode then
			---
			local Direction = (RandomPoint - NearestNode.position).Unit
			local NewPosition = NearestNode.position + Direction * self.Config.StepSize
			---

			if self:_IsPathClear(NearestNode.position, NewPosition) then
				local NewNode = { position = NewPosition, parent = NearestNode, neighbors = {} }
				table.insert(Tree, NewNode)
				table.insert(NearestNode.neighbors, NewNode)
				table.insert(NewNode.neighbors, NearestNode)
				self:_CreateVisualNode(NewPosition, Color3.fromRGB(0, 100, 255), "Node")
			end
			---
		end

		-- Only yield if running as Actor descendant
		if self.IsActorDescendant then
			task.wait()
		end
		---
	end
	---

	self:_Synchronize()
	return Tree
	---
end
---

function Pathfinder:_BuildRRT_Unbounded(StartPosition, GoalPosition)
	---
	self:_Desynchronize()
	---

	local Tree = {}
	local RootNode = { position = StartPosition, parent = nil, neighbors = {} }
	table.insert(Tree, RootNode)
	self:_CreateVisualNode(StartPosition, Color3.fromRGB(255, 255, 0), "StartNode")
	---

	local goalReached = false
	while #Tree < self.Config.ForceMoveMaxNodes do
		---
		if not self.IsMoving then break end -- Early exit if cancelled
		---

		local RandomPoint
		if GoalPosition and math.random() < self.Config.GoalBias then
			RandomPoint = GoalPosition
		else
			RandomPoint = StartPosition + Vector3.new(
				math.random(-self.Config.ExplorationRadius, self.Config.ExplorationRadius),
				0,
				math.random(-self.Config.ExplorationRadius, self.Config.ExplorationRadius)
			)
		end
		---

		local NearestNode = self:_FindNearestNode(Tree, RandomPoint)
		---

		if NearestNode then
			---
			local Direction = (RandomPoint - NearestNode.position).Unit
			local NewPosition = NearestNode.position + Direction * self.Config.StepSize
			---

			if self:_IsPathClear(NearestNode.position, NewPosition) then
				local NewNode = { position = NewPosition, parent = NearestNode, neighbors = {} }
				table.insert(Tree, NewNode)
				table.insert(NearestNode.neighbors, NewNode)
				table.insert(NewNode.neighbors, NearestNode)
				self:_CreateVisualNode(NewPosition, Color3.fromRGB(0, 100, 255), "Node")

				-- Check if we've reached the goal and can stop searching
				if (NewNode.position - GoalPosition).Magnitude < self.Config.StepSize then
					self:_DebugPrint("Unbounded RRT has reached the goal area.")
					goalReached = true
					break
				end
			end
			---
		end

		-- Only yield if running as Actor descendant
		if self.IsActorDescendant then
			task.wait()
		end
		---
	end

	if not goalReached then
		self:_DebugPrint("Unbounded RRT stopped. Reason: Max nodes reached (" .. #Tree .. ") or task cancelled.")
	end
	---

	self:_Synchronize()
	return Tree
	---
end
---

function Pathfinder:_FindAStarPath(Tree, StartNode, GoalNode, ForceFind)
	---
	self:_Desynchronize()
	---

	local OpenSet = {StartNode}
	local CameFrom = {}
	local GScore = {[StartNode] = 0}
	local FScore = {[StartNode] = self:_Heuristic(StartNode, GoalNode)}
	---

	for _, node in ipairs(Tree) do
		if node ~= StartNode then
			GScore[node] = math.huge
			FScore[node] = math.huge
		end
	end
	---

	while #OpenSet > 0 do
		---
		if not ForceFind and not self.IsMoving and not self.IsWandering then
			self:_Synchronize()
			return nil
		end
		---

		table.sort(OpenSet, function(a, b) return FScore[a] < FScore[b] end)
		local Current = table.remove(OpenSet, 1)
		---

		if Current == GoalNode then
			local Path = self:_ReconstructPath(CameFrom, Current)
			self:_Synchronize()
			return Path
		end
		---

		for _, Neighbor in ipairs(Current.neighbors) do
			---
			local TentativeGScore = GScore[Current] + self:_Heuristic(Current, Neighbor)
			if TentativeGScore < GScore[Neighbor] then
				---
				CameFrom[Neighbor] = Current
				GScore[Neighbor] = TentativeGScore
				FScore[Neighbor] = TentativeGScore + self:_Heuristic(Neighbor, GoalNode)
				---

				local IsInOpenSet = false
				for _, nodeInSet in ipairs(OpenSet) do
					if nodeInSet == Neighbor then IsInOpenSet = true; break end
				end
				if not IsInOpenSet then
					table.insert(OpenSet, Neighbor)
				end
				---
			end
			---
		end
		---
	end
	---

	self:_Synchronize()
	return nil
	---
end
---

--// ANIMATION & MESSAGING
---
function Pathfinder:_LoadAnimations()
	---
	if not self.Config.Animations then return end
	---

	for name, animObject in pairs(self.Config.Animations) do
		if animObject:IsA("Animation") then
			---
			local Loaded = self.Animator:LoadAnimation(animObject) :: AnimationTrack
			self.AnimationTracks[name] = Loaded
			---
			if name == "Idle" then
				---
				Loaded.Priority = Enum.AnimationPriority.Idle
				---
			end
			---
		end
	end
	---
end
---

function Pathfinder:_PlayAnimation(AnimationName)
	---
	local TrackToPlay = self.AnimationTracks[AnimationName]
	if not TrackToPlay or TrackToPlay.IsPlaying then return end
	---

	---
	if TrackToPlay and not TrackToPlay.IsPlaying then
		TrackToPlay:Play(0.1)
	end
	---
end
---

function Pathfinder:_SendCompletionMessage(status, details)
	---
	if not self.ActorController then return end
	---
	local message = {
		Status = status, -- "Success", "Failure", "Cancelled"
		Reason = if details then details.Reason else nil,
		-- Use the instance's current task type as a fallback for specific messaging.
		Type = (details and details.Type) or self.CurrentTaskType,
		OriginalGoal = if details then details.OriginalGoal else nil,
		FinalPosition = self.RootPart.Position,
	}
	---
	self.ActorController:SendMessage("PathfinderResult", message)
	self:_DebugPrint("Sent message to ActorController:", status, message.Type, (details and details.Reason) or "N/A")
	---
end

---

--// UTILITY METHODS
---
function Pathfinder:_HasLineOfSight(TargetPart)
	local Origin = self.RootPart.Position
	local TargetPos = TargetPart.Position
	local Direction = (TargetPos - Origin)

	local TargetModel = TargetPart
	while TargetModel and TargetModel.Parent and not TargetModel:IsA("Model") do
		TargetModel = TargetModel.Parent
	end
	if TargetModel == workspace then TargetModel = nil end

	local IgnoreList = {self.NpcModel, self.VizFolder, workspace.Characters}
	if TargetModel then table.insert(IgnoreList, TargetModel) end

	local Params = RaycastParams.new()
	Params.FilterType = Enum.RaycastFilterType.Exclude
	Params.FilterDescendantsInstances = IgnoreList

	local Result = workspace:Raycast(Origin, Direction, Params)

	-- If the raycast hits nothing, or it hits a part of the target model, we have line of sight.
	if not Result or (TargetModel and Result.Instance:IsDescendantOf(TargetModel)) then
		return true
	end

	return false
end
---
function Pathfinder:_IsPathClear(StartPos, EndPos)
	-- Safety check: ensure StartPos and EndPos are valid Vector3s
	if not StartPos or not EndPos or typeof(StartPos) ~= "Vector3" or typeof(EndPos) ~= "Vector3" then
		warn("Invalid StartPos or EndPos in _IsPathClear")
		return false
	end

	self:_Synchronize()

	local Direction = EndPos - StartPos
	local Distance = Direction.Magnitude

	-- Prevent division by zero or near-zero, avoid NaN/Inf
	if Distance < 0.1 or not Distance or Distance ~= Distance or Distance == math.huge then
		self:_CreateVisualConnection(StartPos, EndPos, Color3.fromRGB(0, 255, 0))
		return true
	end

	local DirectionUnit = Direction.Unit

	local CastCFrame = CFrame.new(StartPos)
	local Params = RaycastParams.new()
	Params.FilterType = Enum.RaycastFilterType.Exclude
	Params.FilterDescendantsInstances = {self.NpcModel, self.VizFolder, table.unpack(CollectionService:GetTagged("Blacklist"))}

	local Result = workspace:Blockcast(CastCFrame, self.Config.NpcSize, DirectionUnit * Distance, Params)

	if Result then
		self:_CreateVisualConnection(StartPos, EndPos, Color3.fromRGB(255, 0, 0))
		return false
	else
		self:_CreateVisualConnection(StartPos, EndPos, Color3.fromRGB(0, 255, 0))
		return true
	end
end

---

function Pathfinder:_FindNearestNode(Tree, Point)
	---
	local NearestNode = nil
	local MinDistance = math.huge
	---
	for _, node in ipairs(Tree) do
		local Dist = (node.position - Point).Magnitude
		if Dist < MinDistance then
			MinDistance = Dist
			NearestNode = node
		end
	end
	---
	return NearestNode
	---
end
---

function Pathfinder:_Heuristic(NodeA, NodeB)
	---
	return (NodeA.position - NodeB.position).Magnitude
	---
end
---

function Pathfinder:_ReconstructPath(CameFrom, Current)
	---
	local TotalPath = {Current.position}
	while CameFrom[Current] do
		Current = CameFrom[Current]
		table.insert(TotalPath, 1, Current.position)
	end
	---
	return TotalPath
	---
end
---

--// DEBUG & VISUALIZATION
---
function Pathfinder:_DebugPrint(...)
	---
	if not self.Config.Debug then return end
	print(self.NpcModel.Name .. ":", ...)
	---
end
---

function Pathfinder:_SetupVisualization()
	---
	self:_Synchronize()
	---
	self.VizFolder = Workspace:FindFirstChild("PathfindingViz_" .. self.NpcModel:GetFullName())
	if self.VizFolder then
		self.VizFolder:Destroy()
	end
	---
	self.VizFolder = Instance.new("Folder")
	self.VizFolder.Name = "PathfindingViz_" .. self.NpcModel:GetFullName()
	self.VizFolder.Parent = Workspace
	---
end
---

function Pathfinder:_ClearVisualization()
	---
	if not self.Config.Debug or not self.Config.Visualize then return end
	---
	self:_Synchronize()
	---
	if self.VizFolder then
		self.VizFolder:ClearAllChildren()
	end
	---
end
---

function Pathfinder:_CreateVisualNode(Position, Color, Name)
	---
	if not self.Config.Debug or not self.Config.Visualize then return end
	---
	self:_Synchronize()
	---
	local NodePart = Instance.new("Part")
	NodePart.Size = Vector3.new(1, 1, 1)
	NodePart.Position = Position
	NodePart.Color = Color
	NodePart.Material = Enum.Material.Neon
	NodePart.Anchored = true
	NodePart.CanCollide = false
	NodePart.CanQuery = false
	NodePart.Name = Name
	NodePart.Parent = self.VizFolder
	---
end
---

function Pathfinder:_CreateVisualConnection(StartPos, EndPos, Color)
	---
	if not self.Config.Debug or not self.Config.Visualize then return end
	---
	self:_Synchronize()
	---
	local Distance = (StartPos - EndPos).Magnitude
	if Distance < 0.1 then return end -- Avoid creating zero-size parts
	---
	local Connection = Instance.new("Part")
	---
	Connection.Size = Vector3.new(0.2, 0.2, Distance)
	Connection.CFrame = CFrame.new(StartPos, EndPos) * CFrame.new(0, 0, -Distance / 2)
	Connection.Color = Color
	Connection.Material = Enum.Material.Neon
	Connection.Anchored = true
	Connection.CanCollide = false
	Connection.CanQuery = false
	Connection.Name = "Connection"
	Connection.Parent = self.VizFolder
	---
end
---

return Pathfinder
