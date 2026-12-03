# TECHNOWIZ — Revised 15-Minute Video Demonstration & Voice-Over Script
**A Mobile-Based Competition Management Application**  
*Cebu Technological University – Tabuelan Extension Campus (BSIT Capstone Project)*

> **SPEAKER GUIDE:**  
> **Mitch** – Introduction, Architecture/PWA Access & Conclusion  
> **Arlyn** – Admin Setup, User Management, Question Bank, Quiz Sessions & Official Reports/Certificates  
> **Jenny** – Contestant Registration (Solo/Team), Joining Room, Live Answering, Appeals, Badges & History  
> **Rhealyn** – Quiz Master Command Center, Participant Approval/Readiness, Live Quiz Controls, Appeal Review, Final Tally, Tie-Breaker & Publishing Winners

---

## PART 1: INTRODUCTION, PROJECT BACKGROUND, AND STATEMENT OF THE PROBLEM
**TIME: 00:00 – 01:45**

**[SCREEN: Display the TECHNOWIZ title page, CTU–Tabuelan BSIT logo, and animated Splash Screen transitioning to the Login Screen.]**  
**VOICE-OVER: MITCH**  
Good day to our respected panel of evaluators, faculty members, and guests. We are Bachelor of Science in Information Technology students from Cebu Technological University – Tabuelan Extension Campus, and we are presenting our capstone project entitled **TECHNOWIZ: A Mobile-Based Competition Management Application**.

Academic quiz competitions are widely conducted in schools to evaluate students' knowledge, encourage active participation, and promote academic excellence. However, managing quiz bowls manually—using paper registration sheets, printed question decks, manual score tallies, whiteboard rankings, and hand-typed certificates—often leads to delays, human errors, and disorganized competition workflows.

**[SCREEN: Display the Statement of the Problem highlighting the 6 core problems and the 4 Specific Objectives.]**  
Specifically, our study addresses six major problems: delayed score updates, errors in manual score computation, lack of real-time monitoring, inaccurate rankings, difficulty managing quiz questions, and inefficient participant registration and tracking.

To solve these challenges, we developed **TECHNOWIZ**, a cross-platform Flutter application powered by **Firebase Authentication** and **Cloud Firestore** that runs seamlessly on mobile browsers, desktops, and as an installable **Progressive Web App (PWA)**. Our development is guided by four specific objectives:
1. To design and develop a user-friendly quiz competition system that handles participant registration, quiz management, and question presentation efficiently.
2. To implement a secure Question Bank and automated scoring system that guarantees accurate, fair, and fast computation of results and rankings.
3. To provide real-time monitoring of participant readiness, quiz progress, live scores, and timer controls for Administrators, Quiz Masters, and Contestants.
4. To generate reliable official reports—including contestant records, level score summaries, final rankings, and printable certificates.

In this demonstration, we will walk through the actual end-to-end flow of TECHNOWIZ across all three user roles: **Administrator**, **Contestant**, and **Quiz Master**.

---

## PART 2: OBJECTIVE 1 – ACCOUNT ACCESS, PWA INSTALL, ROLE REGISTRATION & QUIZ SESSION SETUP
**TIME: 01:45 – 05:15**

### A. Login Screen, PWA Installation, Session Persistence & Role Registration
**[SCREEN: Open TECHNOWIZ Login Screen. Highlight Email/Username field, Password field, Remember Me, Forgot Password?, Continue with Google, Sign Up >, and Install TechNoWiz App.]**  
**VOICE-OVER: JENNY**  
We begin at the **Login Screen**, which loads immediately after the animated Splash Screen checks for any saved session. TECHNOWIZ uses **Firebase local persistence**, meaning once a user logs in—even if they close the browser tab or refresh the page—their account and active screen state are automatically preserved.

Users can sign in using their registered email or username and password, use **Continue with Google** for one-tap authentication, recover forgotten credentials through the **Forgot Password?** dialog, or tap **Install TechNoWiz App** to install TECHNOWIZ directly onto their mobile home screen as a Progressive Web App without needing an app store.

**[SCREEN: Tap "Sign Up >" to open the Registration Screen. Show Full Name, Email Address, and the 3 Role Cards: Contestant, Quizmaster, Admin.]**  
To create a new account, users tap **Sign Up**. TECHNOWIZ enforces structured role-based access with three distinct roles: **Contestant**, **Quizmaster**, and **Admin**. Each role routes directly to its own tailored workspace.

**[SCREEN: Select "Contestant", toggle between "Solo Contestant" and "Team Contestant". Fill in Team Name, Team Size, Member 1 & Member 2 Full Names, and matching passwords, then tap "Sign Up".]**  
When selecting **Contestant**, participants choose between **Solo Contestant** for individual events or **Team Contestant** for group competitions. Selecting **Team Contestant** dynamically generates fields for the **Team Name**, **Team Size**, and each **Team Member's Full Name**. Built-in validation ensures all required fields and matching passwords are entered before saving the profile to Cloud Firestore. Once submitted, the contestant lands directly on the **Competitor Dashboard**, displaying their Team Roster banner and Arena Standby status. This directly resolves inefficient participant registration and tracking.

---

### B. Administrator Command Center, User Directory & Question Bank Setup
**[SCREEN: Switch to Administrator account. Show Admin Command Center Dashboard with live KPI cards (Total Users, Total Questions, Total Quiz Events, Ongoing Quizzes), Recent Quiz Sessions, and the top-right navigation drawer.]**  
**VOICE-OVER: ARLYN**  
Next, we move to the **Administrator Command Center**, where competition preparation takes place. The Admin Dashboard provides real-time KPI cards synced from Cloud Firestore showing **Total Users**, **Total Questions**, **Total Quiz Events**, and **Ongoing Quizzes**, along with a live feed of **Recent Quiz Sessions**.

**[SCREEN: Open the top-right navigation drawer and click "Manage Users". Show the role counters (Solo, Teams, Quiz Masters, Admins) and the user list with expanded team members.]**  
From the navigation drawer, **Manage Users** displays live counts for **Solo Contestants**, **Teams**, **Quiz Masters**, and **Admins**. Administrators can inspect every registered account, view team member rosters, check online or offline status, and audit registration dates in one organized directory.

**[SCREEN: Open "Question Bank" from the drawer. Show format distribution cards (Multiple Choice, Identification, True/False, Fill in the Blank), search bar, filter chips, and click "+ Add Question".]**  
Next, the Administrator prepares questions inside the **Question Bank** module, directly addressing **Objective 2** and the difficulty of managing quiz questions. The Question Bank displays live counts across **four supported question formats**: **Multiple Choice**, **Identification**, **True/False**, and **Fill in the Blank**, complete with keyword search, format filters, and edit or delete controls.

**[SCREEN: Inside "Add Question", show Level selector (plus custom Add/Remove Level capability), Question Type dropdown, Question Text field, Options A–D, and switch to Identification to show "Multiple Accepted Answers".]**  
When clicking **+ Add Question**, the Administrator can dynamically manage competition levels—such as Level 1, Level 2, Level 3, or custom levels—choose any of the four formats, enter the question prompt, and define the correct answer. For **Identification** and **Fill in the Blank** questions, TECHNOWIZ supports **Multiple Accepted Answers**. For example, for *"What does CPU stand for?"*, the Admin can save *"Central Processing Unit"*, *"central processing unit"*, and *"CPU"* as valid answers so accurate student responses are never penalized due to capitalization or phrasing differences.

---

### C. Creating, Configuring & Publishing a Quiz Session
**[SCREEN: Open "Quiz Sessions" from the Admin drawer. Show status filters (Waiting, Ongoing, Published, Unpublished) and click "Create Quiz".]**  
**VOICE-OVER: ARLYN**  
Once questions are ready, the Administrator opens **Quiz Sessions** and taps **Create Quiz**. To save setup time for recurring school events, TECHNOWIZ also includes a **Create from previous Event** option that clones an earlier quiz configuration.

**[SCREEN: Fill in Quiz Title ("IT Days Annual Tech Challenge 2026"), Description, Venue Location, Event Date, Start/End Time, and save to show the auto-generated 6-character Quiz Code (e.g., QXLNCG).]**  
Here, the Administrator enters the competition title—**IT Days Annual Tech Challenge 2026**—along with the description, venue location, date, and schedule. Saving the event automatically generates a unique **6-character Quiz Code**, such as **QXLNCG**, which uniquely identifies the room.

**[SCREEN: Open the created session's configuration to show assigning questions per Level (Level 1, Level 2, etc.), configuring answering timer (seconds) and points per correct answer per level, optional Tie Breaker questions, and toggling "Publish".]**  
Inside the session configuration, the Administrator assigns specific questions from the Question Bank to each level, configures the **answering timer** and **points per correct answer** for each level (for example, 1 point for Level 1, 2 points for Level 2, and 3 points for Level 3), and optionally assigns **Tie Breaker** questions. Finally, toggling the session to **Published** makes the competition immediately visible and joinable on Contestant and Quiz Master devices, completing **Objective 1's** preparation flow.

---

## PART 3: OBJECTIVE 3 – JOINING ROOM, PARTICIPANT APPROVAL, READINESS & LIVE QUIZ CONTROL
**TIME: 05:15 – 09:30**

### A. Contestant Joining, Waiting Room & Quiz Master Participant Approval
**[SCREEN: Switch to Contestant device showing the Competitor Dashboard now displaying the published quiz card (or Join Quiz screen entering code QXLNCG). Tap Join to enter the Waiting Room.]**  
**VOICE-OVER: JENNY**  
As soon as the Administrator publishes the quiz, the active event appears on the **Competitor Dashboard**. Contestants can tap the active quiz or enter the **6-character Quiz Code** to send a join request and enter the **Waiting Room**, where they wait for host approval and review the competition instructions.

**[SCREEN: Switch to Quiz Master account. Show Quiz Master Command Center Dashboard (Total Quizzes, Total Contestants, 5-tab bottom navigation: Dashboard, Quizzes, Leaderboard, Contestants/Participants, Profile), then open "Participants / Manage Participants".]**  
**VOICE-OVER: RHEALYN**  
Moving to the **Quiz Master Command Center**, the host monitors real-time attendance and active sessions using the five-tab navigation bar: **Dashboard**, **Quizzes**, **Leaderboard**, **Participants**, and **Profile**. Opening **Manage Participants** displays the active session title, room code, **Total Joined** count, **Ready** count, and incoming join requests. The Quiz Master can **Approve** or **Reject** participants to ensure only official solo and team contestants enter the competition.

**[SCREEN: Show side-by-side or alternating views of Contestant tapping "I'm Ready" on Preparation Screen and Quiz Master's "Contestant Readiness" screen updating live from 0/3 → 2/3 → 3/3 READY with green READY badges.]**  
Once approved, contestants tap the **I'm Ready** button on their mobile devices. On the Quiz Master's **Contestant Readiness** monitor, each participant's status flips from **WAITING** to **READY** in real time, and the readiness counter updates live—for example, from **1/3 READY** to **3/3 READY**—solving the problem of lack of real-time participant monitoring.

---

### B. Synchronized Countdown, Live Quiz Controls, Visual Timer & Auto-Lock
**[SCREEN: Quiz Master taps "Start Quiz". Show the synchronized 3-2-1 countdown on both Quiz Master and Contestant screens, then show the first active question on Quiz Control and Contestant Quiz Screen.]**  
**VOICE-OVER: RHEALYN**  
When all participants are ready, the Quiz Master taps **Start Quiz**. TECHNOWIZ triggers a **synchronized 3-2-1 countdown** across all connected devices so every contestant views the first question at the exact same moment.

During gameplay, the **Quiz Master Live Control Screen** gives the host complete command over the round:
- **Pause and Resume** temporarily freeze the countdown timer on all devices if an announcement or technical interruption occurs, then resume from the exact paused second.
- **Submitted Answers Monitor** displays in real time who has already submitted and who is still answering.
- **Reveal Answer** displays the official correct answer to all participants once answering closes.
- **Next Question** and **End Level** ensure the competition advances strictly at the Quiz Master's pace.

**[SCREEN: Switch to Contestant's mobile Quiz Screen showing Multiple Choice options, then an Identification input field, with the countdown timer ticking down, turning into a visual warning under 5 seconds, and auto-locking at 0.]**  
**VOICE-OVER: JENNY**  
On the **Contestant Quiz Screen**, questions render cleanly according to their format—tappable option cards for **Multiple Choice** and **True/False**, or a text input field for **Identification** and **Fill in the Blank**. A live **visual countdown timer** tracks remaining seconds. When fewer than **5 seconds** remain, the timer displays an urgent visual warning; at **0 seconds**, the input field **automatically locks**, preventing late submissions and enforcing strict fairness across all participants.

---

## PART 4: OBJECTIVE 2 & 3 – AUTOMATED SCORING, LIVE ANSWER APPEALS, MULTI-LEVEL TALLY & TIE-BREAKER
**TIME: 09:30 – 12:30**

### A. Automated Scoring & Contest Answer (Live Appeal Workflow)
**[SCREEN: Show Contestant submitting an answer and receiving automated score feedback, then tapping "Contest Answer", typing a short justification, and submitting the appeal.]**  
**VOICE-OVER: JENNY**  
As soon as answers are submitted, TECHNOWIZ's **automated scoring engine** evaluates responses against the configured correct answers—including any **Multiple Accepted Answers**—and immediately awards the Admin-configured points for that level, eliminating manual calculation delays and computation errors.

If a contestant believes their answer was marked incorrectly—such as an unconfigured synonym or spelling nuance—they can tap **Contest Answer**, enter a brief explanation, and submit an official appeal directly to the Quiz Master.

**[SCREEN: Switch to Quiz Master's Quiz Control screen showing the incoming Appeal Alert card with the contestant's answer, explanation, and APPROVE / REJECT buttons. Tap APPROVE and show the live Leaderboard updating.]**  
**VOICE-OVER: RHEALYN**  
On the Quiz Master's screen, the appeal appears immediately for review. The Quiz Master inspects the contestant's submitted response and reason, then taps **Approve** or **Reject**. Approving an appeal immediately credits the exact level points to the contestant and updates the **Live Leaderboard** in real time across the Quiz Master, Admin, and Contestant views.

---

### B. Final Tally, Multi-Level Progression, Smart Tie-Breaker & Publishing Winners
**[SCREEN: Quiz Master ends the level to open the "Final Tally" screen. Show the structured DataTable: RANK (with gold/silver/bronze & TIE badges), CONTESTANT (with SOLO/TEAM badges), LEVEL 1 / LEVEL 2 score pills, TOTAL SCORE, and bottom buttons ("TIE BREAKER" & "PUBLISH WINNERS" / "LEVEL RESULTS").]**  
**VOICE-OVER: RHEALYN**  
When a round finishes, TECHNOWIZ opens the **Final Tally** scoreboard. Every contestant is displayed in a structured table showing their **Rank**, **Solo or Team badge**, individual **Level Score columns**, **Tie-Breaker points** when applicable, and **Total Score**.

For multi-level competitions, tapping **LEVEL RESULTS** allows the Quiz Master to review standings and mark contestants as **Proceeding** to the next level or **Eliminated**, with eliminated contestants cleanly separated in subsequent rounds.

**[SCREEN: Demonstrate a Tie Detected state on Final Tally. Show the amber "Tie detected" banner, tap "TIE BREAKER" to show the Tie Breaker Review dialog listing tied groups, Admin Tie Breaker Questions, manual "+1 PT" option, and starting a Sudden-Death Tie-Breaker round.]**  
At the final round, TECHNOWIZ automatically detects ties based on equal regular-level scores.
- When **Admin has configured Tie Breaker questions**, the amber banner alerts the Quiz Master to tap **TIE BREAKER**. The Quiz Master opens **Tie Breaker Review**, inspects the tied contestants and Admin's prepared Tie Breaker questions, and launches a **Sudden-Death Tie-Breaker Round**. Only tied contestants confirm **Tie Breaker Readiness** and compete, while all other participants watch as spectators. Tie-breaker points are tracked strictly separately (**+1 pt per correct tie-breaker answer**) so they break ties only within the tied score group and never overtake higher locked ranks.
- If the **Admin did not configure any Tie Breaker questions** for the session, TECHNOWIZ smartly unlocks the **PUBLISH WINNERS** button automatically so the Quiz Master can publish the official tied results immediately, while still keeping the **TIE BREAKER** review button accessible for optional manual resolution.

**[SCREEN: Tap "PUBLISH WINNERS" and confirm. Show Quiz Master's "Final Ranking" podium, then switch to Contestant device showing the "Published Winners" celebration dialog, "Badges" tab (19 badges across Rankings, Mastery, Milestones, Prestige, Unlocked), and "History" tab.]**  
Once all standings are finalized, the Quiz Master taps **PUBLISH WINNERS**. TECHNOWIZ locks the official final ranks and scores in Cloud Firestore and displays the **Final Ranking Podium**. Simultaneously, Contestant devices display the **Published Winners** announcement, record the completed session inside **Quiz History**, and automatically evaluate and unlock achievements across TECHNOWIZ's **19 Competitor Badges**—categorized under **Rankings**, **Mastery**, **Milestones**, and **Prestige**—motivating continued student engagement.

---

## PART 5: OBJECTIVE 4 – OFFICIAL REPORTS, PDF EXPORT & CERTIFICATE GENERATION
**TIME: 12:30 – 14:00**

**[SCREEN: Switch to Administrator account and open "Reports & Analytics". Show the search bar / quiz selector dropdown, the 3 report tabs ("Final Rankings", "Score Summaries", "Contestant Records"), and the top action buttons ("Export Official PDF Report", "Print Certificates", "Manage Certificate").]**  
**VOICE-OVER: ARLYN**  
Finally, to fulfill our **fourth specific objective**, the Administrator opens **Reports & Analytics** and selects the completed competition by searching its title or 6-character code. All official event records are automatically compiled into three organized tabs:
1. **Final Rankings** — showing verified podium placements, tie-breaker points, and winner badges.
2. **Score Summaries** — displaying a dynamic, level-by-level point breakdown matching every level configured for the event.
3. **Contestant Records** — listing the complete directory of solo and team participants along with all registered team members.

**[SCREEN: Click "Manage Certificate" to show customizable official signatories, then click "Export Official PDF Report" and "Print Certificates" to preview the generated PDF layout with signatory lines.]**  
Before exporting, the Administrator can tap **Manage Certificate** to customize the official signatory names and titles—such as the **Quiz Master**, **Department Chairperson**, and **Campus Director or Dean**.

Clicking **Export Official PDF Report** generates a complete, ready-to-print official report containing competition metadata, participant records, level score summaries, final rankings, and designated signature lines. Clicking **Print Certificates** instantly generates official winner and participation certificates directly from the verified standings—eliminating hours of manual post-event documentation.

---

## PART 6: CONCLUSION AND SUMMARY OF OBJECTIVES
**TIME: 14:00 – 15:00**

**[SCREEN: Show a fast recap montage of Admin Command Center, Competitor Badges & Live Quiz, Quiz Master Final Tally, Official PDF Report, and close on the TECHNOWIZ CTU–Tabuelan Title Card.]**  
**VOICE-OVER: MITCH**  
In conclusion, **TECHNOWIZ: A Mobile-Based Competition Management Application** unifies the entire academic quiz bowl lifecycle into one responsive, installable mobile-and-web platform:
- **Objective 1** is achieved through persistent PWA authentication, role-based access, Solo and Team registration, dynamic Quiz Session setup with auto-generated 6-character room codes, and structured question presentation.
- **Objective 2** is achieved through the multi-format Question Bank, Multiple Accepted Answers, configurable level point weights, real-time automated scoring, live Contest Answer appeals, and smart Tie-Breaker management.
- **Objective 3** is achieved through live participant approval, real-time readiness counters, synchronized countdowns, Quiz Master Pause/Resume and reveal controls, 5-second visual timer warnings with auto-lock, and instant live leaderboards.
- **Objective 4** is achieved through one-click **Official PDF Reports**, **Score Summaries**, **Contestant Records**, and **Printable Certificates** with customizable signatories.

By replacing manual, error-prone competition workflows with real-time cloud synchronization, TECHNOWIZ delivers faster, fairer, and more organized academic competitions for students and educators alike.

Thank you very much for watching our demonstration of **TECHNOWIZ**.
